###############################################################################
# Branch site: a standalone VM-Series in its own VPC networks, IPsec to the
# HA pair
#
#   branch 10.200.0.0/16 (one zone)                    security site 10.100.0.0/16
#     nic0 mgmt          10.200.0.10  (mgmt public IP)
#     nic1 e1/1 untrust  10.200.1.10  (branch public IP) ==IPsec==> floating IP (active node)
#     nic2 e1/2 trust    10.200.2.10  <- branch workload default route next hop
#     workload 10.200.10.0/24 (in the trust network)
#
# The tunnel is route-based IKEv2 with NAT-T. The branch sits behind Google
# Cloud's 1:1 NAT (its untrust external IP), so it identifies itself by its
# public IP. The HA pair's end is the floating IP, which always reaches the
# active node, so a failover changes nothing at the branch.
#
# No load balancer here, so no management-interface swap: nic0 is management,
# as on any standalone VM-Series.
#
# Terraform builds the networks, the firewall and its bootstrap (interfaces,
# zones, routes, egress policy, license). The tunnel itself is configured by
# scripts/configure.py over the XML API, on all three firewalls, so that
# PAN-OS encrypts the pre-shared key and the pair needs no rebuild to get it.
###############################################################################

locals {
  branch_enabled = var.deploy_branch ? 1 : 0

  branch_zone         = var.branch_zone != "" ? var.branch_zone : local.zones[0]
  branch_machine_type = var.branch_machine_type != "" ? var.branch_machine_type : var.machine_type
  branch_name         = "${var.name_prefix}-branch-fw"

  branch_subnet_cidrs = {
    mgmt    = cidrsubnet(var.branch_vpc_cidr, 8, 0)
    untrust = cidrsubnet(var.branch_vpc_cidr, 8, 1)
    trust   = cidrsubnet(var.branch_vpc_cidr, 8, 2)
  }
  branch_workload_cidr = cidrsubnet(var.branch_vpc_cidr, 8, 10)

  branch_fw_ips = {
    for role, cidr in local.branch_subnet_cidrs : role => cidrhost(cidr, var.host_index)
  }

  # nic0 = management, nic1 = ethernet1/1, nic2 = ethernet1/2. No HA link.
  branch_nic_order = ["mgmt", "untrust", "trust"]

  # Network tag that scopes the branch default route to the workload, so it
  # never applies to the firewall's own trust NIC.
  branch_workload_tag = "${var.name_prefix}-branch-workload"

  hub_tunnel_ip    = cidrhost(var.tunnel_cidr, 1)
  branch_tunnel_ip = cidrhost(var.tunnel_cidr, 2)

  branch_auth_codes       = trimspace(var.branch_auth_codes) != "" ? var.branch_auth_codes : var.panos_auth_codes
  branch_write_authcodes  = var.deploy_branch && var.license_type == "byol" && nonsensitive(trimspace(local.branch_auth_codes) != "")
  effective_ipsec_psk     = var.ipsec_psk != "" ? var.ipsec_psk : random_password.ipsec_psk.result
  effective_ipsec_ppk     = var.ipsec_ppk != "" ? var.ipsec_ppk : random_id.ipsec_ppk.hex
  branch_workload_enabled = var.deploy_branch && var.deploy_test_workloads ? 1 : 0
}

# Two CIDRs overlap when they share a network at the shorter of their prefixes.
# (Terraform has no cidrcontains(); OpenTofu does.)
locals {
  overlap_prefix = min(split("/", var.vpc_cidr)[1], split("/", var.branch_vpc_cidr)[1])
  cidrs_overlap = (
    cidrhost("${cidrhost(var.vpc_cidr, 0)}/${local.overlap_prefix}", 0) ==
    cidrhost("${cidrhost(var.branch_vpc_cidr, 0)}/${local.overlap_prefix}", 0)
  )
}

check "branch_cidr_does_not_overlap" {
  assert {
    condition     = !var.deploy_branch || !local.cidrs_overlap
    error_message = "branch_vpc_cidr overlaps vpc_cidr; the two are routed to each other over the tunnel."
  }
}

###############################################################################
# IKE pre-shared key
###############################################################################

resource "random_password" "ipsec_psk" {
  length  = 32
  special = false
}

resource "local_sensitive_file" "ipsec_psk" {
  count = local.branch_enabled

  filename        = "${path.module}/.secrets/ipsec_psk"
  content         = local.effective_ipsec_psk
  file_permission = "0600"
}

###############################################################################
# Post-quantum pre-shared key (RFC 8784 PPK)
#
# Mixed into the IKEv2 key derivation on top of the DH20 + ML-KEM exchanges
# and never sent on the wire, so recorded traffic cannot be decrypted later
# by a quantum computer even if every public-key exchange were broken.
# 32 random bytes = 64 hex characters (256 bits), the strength Palo Alto
# recommends. Separate from the PSK above, which only authenticates.
###############################################################################

resource "random_id" "ipsec_ppk" {
  byte_length = 32
}

resource "local_sensitive_file" "ipsec_ppk" {
  count = local.branch_enabled

  filename        = "${path.module}/.secrets/ipsec_ppk"
  content         = local.effective_ipsec_ppk
  file_permission = "0600"
}

###############################################################################
# VPC networks, subnets, routes
#
#  mgmt, untrust -> default internet gateway
#  trust         -> 0.0.0.0/0 via the branch firewall, workload only (tag)
###############################################################################

resource "google_compute_network" "branch" {
  for_each = var.deploy_branch ? local.branch_subnet_cidrs : {}

  name                    = "${var.name_prefix}-branch-${each.key}"
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"
}

resource "google_compute_subnetwork" "branch" {
  for_each = var.deploy_branch ? local.branch_subnet_cidrs : {}

  name                     = "${var.name_prefix}-branch-${each.key}"
  network                  = google_compute_network.branch[each.key].id
  region                   = var.region
  ip_cidr_range            = each.value
  private_ip_google_access = true
}

resource "google_compute_subnetwork" "branch_workload" {
  count = local.branch_enabled

  name                     = "${var.name_prefix}-branch-workload"
  network                  = google_compute_network.branch["trust"].id
  region                   = var.region
  ip_cidr_range            = local.branch_workload_cidr
  private_ip_google_access = true
}

resource "google_compute_route" "branch_workload_default" {
  count = local.branch_enabled

  name        = "${var.name_prefix}-branch-default-via-fw"
  network     = google_compute_network.branch["trust"].id
  dest_range  = "0.0.0.0/0"
  next_hop_ip = local.branch_fw_ips["trust"]
  priority    = 100
  tags        = [local.branch_workload_tag]

  depends_on = [google_compute_instance.branch_fw]
}

###############################################################################
# VPC firewall rules
###############################################################################

resource "google_compute_firewall" "branch_mgmt_admin" {
  count = var.deploy_branch && length(var.mgmt_allowed_cidrs) > 0 ? 1 : 0

  name          = "${var.name_prefix}-branch-mgmt-admin"
  network       = google_compute_network.branch["mgmt"].id
  description   = "PAN-OS web UI / XML API and CLI"
  source_ranges = var.mgmt_allowed_cidrs

  allow {
    protocol = "tcp"
    ports    = ["443", "22"]
  }
}

resource "google_compute_firewall" "branch_mgmt_admin_workstation" {
  count = var.deploy_branch && length(var.admin_workstation_cidrs) > 0 ? 1 : 0

  name          = "${var.name_prefix}-branch-mgmt-admin-workstation"
  network       = google_compute_network.branch["mgmt"].id
  description   = "Admin Workstation"
  source_ranges = var.admin_workstation_cidrs

  allow {
    protocol = "all"
  }
}

# Nothing is published at the branch, so unlike the pair's untrust network
# this one admits only the tunnel peer (IKE, NAT-T, ESP, ICMP).
resource "google_compute_firewall" "branch_untrust_peer" {
  count = local.branch_enabled

  name          = "${var.name_prefix}-branch-untrust-peer"
  network       = google_compute_network.branch["untrust"].id
  description   = "IPsec from the HA pair floating IP"
  source_ranges = ["${google_compute_address.floating.address}/32"]

  allow {
    protocol = "all"
  }
}

resource "google_compute_firewall" "branch_trust_inside" {
  count = local.branch_enabled

  name          = "${var.name_prefix}-branch-trust-inside"
  network       = google_compute_network.branch["trust"].id
  description   = "Branch workload traffic, and the security site over the tunnel"
  source_ranges = [var.branch_vpc_cidr, var.vpc_cidr]

  allow {
    protocol = "all"
  }
}

resource "google_compute_firewall" "branch_iap_ssh" {
  count = local.branch_workload_enabled

  name          = "${var.name_prefix}-branch-iap-ssh"
  network       = google_compute_network.branch["trust"].id
  description   = "SSH from Identity-Aware Proxy TCP forwarding"
  source_ranges = [local.iap_range]
  target_tags   = [local.branch_workload_tag]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

###############################################################################
# Service account: of the bootstrap buckets, only its own. No failover permissions.
###############################################################################

resource "google_service_account" "branch_fw" {
  count = local.branch_enabled

  account_id   = "${var.name_prefix}-branch-fw"
  display_name = "Branch VM-Series (${var.name_prefix})"
  description  = "Bootstrap read for the branch VM-Series"
}

# Project roles: the same read-only VM-Series set as the pair, in
# service_accounts.tf.

###############################################################################
# Bootstrap package, in its own bucket
###############################################################################

locals {
  branch_bootstrap_xml = templatefile("${path.module}/templates/branch-bootstrap.xml.tftpl", {
    hostname         = local.branch_name
    config_version   = var.panos_config_version
    timezone         = var.timezone
    admin_username   = var.admin_username
    admin_phash      = data.external.admin_phash.result.phash
    admin_public_key = base64encode(trimspace(tls_private_key.fw.public_key_openssh))
    permitted_ips    = local.panos_permitted_ips
    branch_cidr      = var.branch_vpc_cidr
    untrust_gateway  = cidrhost(local.branch_subnet_cidrs["untrust"], 1)
    trust_gateway    = cidrhost(local.branch_subnet_cidrs["trust"], 1)
  })

  branch_init_cfg = templatefile("${path.module}/templates/init-cfg.txt.tftpl", {
    hostname            = local.branch_name
    mgmt_interface_swap = false
  })

  # Same layout as the pair's packages (see bootstrap.tf). A license/
  # placeholder stands in for the authcodes file when there is no code.
  branch_bootstrap_objects = merge(
    {
      "config/init-cfg.txt"  = local.branch_init_cfg
      "config/bootstrap.xml" = local.branch_bootstrap_xml
      "software/"            = " "
      "content/"             = " "
      "plugins/"             = " "
    },
    local.branch_write_authcodes ? {} : { "license/" = " " },
  )
}

resource "google_storage_bucket" "branch_bootstrap" {
  count = local.branch_enabled

  name          = "${local.branch_name}-bootstrap-${random_id.bucket_suffix.hex}"
  location      = var.region
  force_destroy = true

  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"

  versioning {
    enabled = true
  }
}

resource "google_storage_bucket_iam_member" "branch_fw_bootstrap_read" {
  count = local.branch_enabled

  bucket = google_storage_bucket.branch_bootstrap[0].name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.branch_fw[0].email}"
}

resource "google_storage_bucket_object" "branch_bootstrap" {
  for_each = var.deploy_branch ? local.branch_bootstrap_objects : {}

  bucket  = google_storage_bucket.branch_bootstrap[0].name
  name    = each.key
  content = each.value
}

# Separate from the map above so the auth code never lands in a for_each key
# or a non-sensitive value.
resource "google_storage_bucket_object" "branch_authcodes" {
  count = local.branch_write_authcodes ? 1 : 0

  bucket       = google_storage_bucket.branch_bootstrap[0].name
  name         = "license/authcodes"
  content      = "${trimspace(local.branch_auth_codes)}\n"
  content_type = "text/plain"
}

resource "local_file" "rendered_branch_bootstrap" {
  count = local.branch_enabled

  filename        = "${path.module}/.rendered/${local.branch_name}-bootstrap.xml"
  content         = local.branch_bootstrap_xml
  file_permission = "0600"
}

###############################################################################
# Addresses, instance
###############################################################################

resource "google_compute_address" "branch_public" {
  for_each = var.deploy_branch ? toset(["mgmt", "untrust"]) : toset([])

  name   = "${local.branch_name}-${each.key}-public"
  region = var.region
}

resource "google_compute_address" "branch_internal" {
  for_each = var.deploy_branch ? local.branch_fw_ips : {}

  name         = "${local.branch_name}-${each.key}"
  region       = var.region
  address_type = "INTERNAL"
  subnetwork   = google_compute_subnetwork.branch[each.key].id
  address      = each.value
}

resource "google_compute_instance" "branch_fw" {
  count = local.branch_enabled

  name           = local.branch_name
  zone           = local.branch_zone
  machine_type   = local.branch_machine_type
  can_ip_forward = true

  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image = local.image
      size  = var.boot_disk_size
      type  = var.boot_disk_type
    }
  }

  dynamic "network_interface" {
    for_each = local.branch_nic_order
    content {
      subnetwork = google_compute_subnetwork.branch[network_interface.value].id
      network_ip = google_compute_address.branch_internal[network_interface.value].address

      dynamic "access_config" {
        for_each = contains(["mgmt", "untrust"], network_interface.value) ? [1] : []
        content {
          nat_ip = google_compute_address.branch_public[network_interface.value].address
        }
      }
    }
  }

  metadata = {
    vmseries-bootstrap-gce-storagebucket = google_storage_bucket.branch_bootstrap[0].name
    serial-port-enable                   = "true"
    ssh-keys                             = local.ssh_keys_metadata
  }

  service_account {
    email  = google_service_account.branch_fw[0].email
    scopes = ["cloud-platform"]
  }

  depends_on = [
    google_storage_bucket_object.branch_bootstrap,
    google_storage_bucket_object.branch_authcodes,
    google_storage_bucket_iam_member.branch_fw_bootstrap_read,
    google_project_iam_member.vmseries,
  ]

  lifecycle {
    ignore_changes = [boot_disk[0].initialize_params[0].image]
  }
}

###############################################################################
# Branch test workload (same web server as the pair's workloads)
###############################################################################

resource "google_compute_instance" "branch_workload" {
  count = local.branch_workload_enabled

  name         = "${var.name_prefix}-branch-workload"
  zone         = local.branch_zone
  machine_type = var.workload_machine_type
  tags         = [local.branch_workload_tag]

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.branch_workload[0].id
    network_ip = cidrhost(local.branch_workload_cidr, var.host_index)
  }

  metadata = {
    enable-oslogin = "TRUE"
    startup-script = file("${path.module}/scripts/workload-web.sh")
  }

  service_account {
    email  = google_service_account.workload[0].email
    scopes = ["cloud-platform"]
  }

  shielded_instance_config {
    enable_secure_boot = true
  }

  allow_stopping_for_update = true

  lifecycle {
    ignore_changes = [boot_disk[0].initialize_params[0].image]
  }

  depends_on = [google_compute_instance.branch_fw]
}
