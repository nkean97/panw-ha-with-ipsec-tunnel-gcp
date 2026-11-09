###############################################################################
# Locals, image lookup, and derived addressing
#
# Topology (multi-zone Active/Passive, load-balancer driven failover):
#
#   zone A (fw-a, priority 50, active)          zone B (fw-b, priority 100, passive)
#     nic0 e1/1 untrust 10.x.2.10  <-- external passthrough NLB (floating IP) -->  10.x.2.11
#     nic1 mgmt         10.x.0.10  <----- HA1 (mgmt, TCP 28769/28260) ------->  10.x.0.11
#     nic2 e1/2 trust   10.x.3.10  <-- internal passthrough NLB (next hop) --->  10.x.3.11
#     nic3 e1/3 HA2     10.x.1.10  <----- HA2 (UDP 29281) ------------------->  10.x.1.11
#
# Google Cloud puts every NIC of a VM in a DIFFERENT VPC network, so the pair
# uses four: untrust, mgmt, trust and ha2. Subnets are regional, so both
# firewalls share one subnet per role even though they run in two zones.
#
# Failover needs no API calls. Both firewalls are backends of two load
# balancers whose health checks probe the firewall itself. Only the active
# node's dataplane answers, so the floating public IP (external NLB) and the
# workloads' default route (internal NLB as next hop) both follow it.
#
# The external passthrough NLB only delivers to nic0, so the VM-Series
# management-interface swap is on: nic0 = ethernet1/1 (untrust), nic1 = mgmt.
###############################################################################

data "google_project" "this" {}

locals {
  zones = var.zones

  # VM-Series image published by Palo Alto Networks (or an explicit override).
  image = var.image != "" ? var.image : data.google_compute_image.vmseries[0].self_link

  # ---- Subnet CIDRs -------------------------------------------------------
  # cidrsubnet(10.100.0.0/16, 8, N) => 10.100.N.0/24
  subnet_cidrs = {
    for role, offset in var.subnet_offsets : role => cidrsubnet(var.vpc_cidr, 8, offset)
  }
  workload_cidrs = [for o in var.workload_offsets : cidrsubnet(var.vpc_cidr, 8, o)]

  # Google Cloud reserves .1 of every subnet as the default gateway.
  subnet_gateways = { for role, cidr in local.subnet_cidrs : role => cidrhost(cidr, 1) }

  # ---- Firewall NIC addressing -------------------------------------------
  # Index 0 => fw-a, index 1 => fw-b. Same subnet, consecutive host numbers.
  fw_ips = {
    for role, cidr in local.subnet_cidrs :
    role => [cidrhost(cidr, var.host_index), cidrhost(cidr, var.host_index + 1)]
  }

  # Internal NLB front end in the trust subnet: the next hop of every
  # workload, and an address both firewalls carry on loopback.2 so they can
  # answer its health check.
  trust_lb_ip = cidrhost(local.subnet_cidrs["trust"], var.trust_lb_host_index)

  # Source ranges of Google Cloud load-balancer health checks.
  # Internal passthrough NLB: 35.191.0.0/16, 130.211.0.0/22.
  # External passthrough NLB: 35.191.0.0/16, 209.85.152.0/22, 209.85.204.0/22.
  hc_ranges_internal = ["35.191.0.0/16", "130.211.0.0/22"]
  hc_ranges_external = ["35.191.0.0/16", "209.85.152.0/22", "209.85.204.0/22"]
  hc_ranges_all      = distinct(concat(local.hc_ranges_internal, local.hc_ranges_external))

  # Health checks open TCP 443 to the load balancer address on the firewall
  # (loopback.1 / loopback.2, interface management profile "lb-health").
  hc_port = 443

  # IAP TCP forwarding (SSH to the test workloads without public IPs).
  iap_range = "35.235.240.0/20"

  # ---- Per-firewall definition -------------------------------------------
  firewalls = {
    "a" = {
      index           = 0
      name            = "${var.name_prefix}-fw-a"
      hostname        = "${var.name_prefix}-fw-a"
      zone            = local.zones[0]
      device_priority = 50 # lower wins the election -> active
    }
    "b" = {
      index           = 1
      name            = "${var.name_prefix}-fw-b"
      hostname        = "${var.name_prefix}-fw-b"
      zone            = local.zones[1]
      device_priority = 100
    }
  }

  ha2_netmask = cidrnetmask(local.subnet_cidrs["ha2"])

  # Inbound DNAT target: an explicit IP, else the first test workload (whose
  # test web server shows its own IP). configure.py creates the rules.
  inbound_target_ip = (
    var.inbound_target_ip != "" ? var.inbound_target_ip :
    var.deploy_test_workloads ? google_compute_instance.workload[0].network_interface[0].network_ip : ""
  )
  inbound_dnat_enabled = var.enable_inbound_dnat && local.inbound_target_ip != ""

  effective_admin_password = var.admin_password != "" ? var.admin_password : random_password.admin.result

  # "admin:<openssh key>" for the instance ssh-keys metadata; PAN-OS installs
  # it for the built-in admin account.
  ssh_keys_metadata = "admin:${trimspace(tls_private_key.fw.public_key_openssh)}"
}

###############################################################################
# VM-Series image (fails the plan early if the release does not exist)
###############################################################################

data "google_compute_image" "vmseries" {
  count   = var.image == "" ? 1 : 0
  project = "paloaltonetworksgcp-public"
  name    = "vmseries-flex-${var.license_type}-${replace(var.panos_version, ".", "")}"
}

###############################################################################
# Admin credentials
###############################################################################

resource "random_password" "admin" {
  length  = 24
  special = true
  # PAN-OS rejects several punctuation characters in passwords set via config.
  override_special = "!@#%^*_-+="
  min_lower        = 2
  min_upper        = 2
  min_numeric      = 2
  min_special      = 2
}

# PAN-OS stores the superuser password as a sha256-crypt ($5$) hash, the format
# `request password-hash` emits. ($6$ loaded but every login was rejected.)
# Python 3.13 removed `crypt` and macOS ships LibreSSL (no `openssl passwd -5`), so we
# use the bundled pure-Python implementation, which is unit-tested against the
# SHA-crypt reference vectors (scripts/sha512_crypt.py --selftest).
data "external" "admin_phash" {
  program = ["python3", "${path.module}/scripts/phash_helper.py"]

  query = {
    password = local.effective_admin_password
  }
}

resource "local_sensitive_file" "admin_password" {
  filename        = "${path.module}/.secrets/admin_password"
  content         = local.effective_admin_password
  file_permission = "0600"
}

###############################################################################
# SSH keypair (PAN-OS admin SSH)
###############################################################################

resource "tls_private_key" "fw" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "local_sensitive_file" "ssh_key" {
  filename        = "${path.module}/.secrets/${var.name_prefix}-key.pem"
  content         = tls_private_key.fw.private_key_pem
  file_permission = "0600"
}
