###############################################################################
# Bootstrap packages in Cloud Storage
#
# VM-Series reads its package at first boot from the bucket named in the
# instance metadata key vmseries-bootstrap-gce-storagebucket. Required layout:
#
#   config/init-cfg.txt      mgmt-plane bootstrap parameters
#   config/bootstrap.xml     full PAN-OS running config
#   license/authcodes        BYOL auth code(s)
#   software/                (must exist, may be empty)
#   content/                 (must exist, may be empty)
#   plugins/                 (must exist, may be empty)
#
# Each firewall gets its OWN bucket because init-cfg.txt and bootstrap.xml
# differ per node (hostname, HA2 IP, peer IP, device priority), and a bucket
# per firewall lets each service account read only its own package.
###############################################################################

resource "random_id" "bucket_suffix" {
  byte_length = 4
}

locals {
  # Directories the bootstrap process expects to exist, even when empty.
  # Cloud Storage has no directories; an object named "<dir>/" is the folder
  # placeholder Cloud Storage clients recognise. (Its content is one space:
  # the provider will not upload an empty string.)
  bootstrap_empty_dirs = ["software/", "content/", "plugins/"]

  # Whether auth codes were supplied. nonsensitive() is safe and necessary
  # here: this is a boolean "were any codes given", not the codes themselves,
  # and for_each cannot take a sensitive-derived value.
  write_authcodes = var.license_type == "byol" && nonsensitive(trimspace(var.panos_auth_codes) != "")

  # PAN-OS permitted-ip is a second, independent filter in front of the
  # management plane -- and unlike the VPC firewall rule it is baked into the
  # running config at first boot, so it cannot be widened later without
  # rebuilding the instance. When management is deliberately open, emit no
  # permitted-ip block at all rather than an entry of 0.0.0.0/0: that is the
  # PAN-OS-native way to express "unrestricted", and it keeps the GUI and the
  # XML API reachable from any source address.
  #
  # The list covers admin_workstation_cidrs too: otherwise the "Admin
  # Workstation" VPC firewall rule would admit a host that PAN-OS itself then
  # refuses.
  panos_mgmt_sources  = distinct(concat(var.mgmt_allowed_cidrs, var.admin_workstation_cidrs))
  panos_permitted_ips = contains(local.panos_mgmt_sources, "0.0.0.0/0") ? [] : local.panos_mgmt_sources

  bootstrap_renders = {
    for key, fw in local.firewalls : key => {
      init_cfg = templatefile("${path.module}/templates/init-cfg.txt.tftpl", {
        hostname = fw.hostname
        # nic0 must be the dataplane for the external passthrough NLB.
        mgmt_interface_swap = true
      })

      bootstrap_xml = templatefile("${path.module}/templates/bootstrap.xml.tftpl", {
        hostname         = fw.hostname
        config_version   = var.panos_config_version
        timezone         = var.timezone
        admin_username   = var.admin_username
        admin_phash      = data.external.admin_phash.result.phash
        admin_public_key = base64encode(trimspace(tls_private_key.fw.public_key_openssh))
        permitted_ips    = local.panos_permitted_ips
        vpc_cidr         = var.vpc_cidr
        ha_group_id      = var.ha_group_id
        device_priority  = fw.device_priority

        # HA2 is a dedicated, statically-addressed interface (ethernet1/3).
        # PAN-OS HA interfaces cannot use DHCP.
        ha2_ip      = local.fw_ips["ha2"][fw.index]
        ha2_netmask = local.ha2_netmask
        ha2_gateway = local.subnet_gateways["ha2"]

        # HA1 rides the management interface; peer is the other node's mgmt IP.
        peer_mgmt_ip = local.fw_ips["mgmt"][1 - fw.index]

        # Dataplane next hops (the Google Cloud gateway of each subnet).
        untrust_gateway = local.subnet_gateways["untrust"]
        trust_gateway   = local.subnet_gateways["trust"]

        # Load-balancer front ends carried on loopbacks, so each firewall
        # answers the health checks only while its dataplane is active.
        floating_ip        = google_compute_address.floating.address
        trust_lb_ip        = local.trust_lb_ip
        hc_port            = local.hc_port
        hc_ranges_all      = local.hc_ranges_all
        hc_ranges_internal = local.hc_ranges_internal
      })
    }
  }
}

resource "google_storage_bucket" "bootstrap" {
  for_each = local.firewalls

  name          = "${each.value.name}-bootstrap-${random_id.bucket_suffix.hex}"
  location      = var.region
  force_destroy = true

  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"

  versioning {
    enabled = true
  }
}

resource "google_storage_bucket_iam_member" "fw_bootstrap_read" {
  for_each = local.firewalls

  bucket = google_storage_bucket.bootstrap[each.key].name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.fw.email}"
}

###############################################################################
# Rendered bootstrap content, per firewall
###############################################################################

resource "google_storage_bucket_object" "init_cfg" {
  for_each = local.firewalls

  bucket       = google_storage_bucket.bootstrap[each.key].name
  name         = "config/init-cfg.txt"
  content      = local.bootstrap_renders[each.key].init_cfg
  content_type = "text/plain"
}

resource "google_storage_bucket_object" "bootstrap_xml" {
  for_each = local.firewalls

  bucket       = google_storage_bucket.bootstrap[each.key].name
  name         = "config/bootstrap.xml"
  content      = local.bootstrap_renders[each.key].bootstrap_xml
  content_type = "application/xml"
}

# BYOL auth codes. Only written when license_type = "byol" and codes were
# supplied -- an empty authcodes file makes the bootstrap licensing step fail.
resource "google_storage_bucket_object" "authcodes" {
  for_each = {
    for k, v in local.firewalls : k => v if local.write_authcodes
  }

  bucket       = google_storage_bucket.bootstrap[each.key].name
  name         = "license/authcodes"
  content      = "${trimspace(var.panos_auth_codes)}\n"
  content_type = "text/plain"
}

resource "google_storage_bucket_object" "empty_dirs" {
  for_each = {
    for pair in setproduct(keys(local.firewalls), concat(
      local.bootstrap_empty_dirs,
      # When no auth codes are supplied the license/ directory must still exist.
      local.write_authcodes ? [] : ["license/"],
    )) :
    "${pair[0]}-${pair[1]}" => { fw_key = pair[0], dir = pair[1] }
  }

  bucket  = google_storage_bucket.bootstrap[each.value.fw_key].name
  name    = each.value.dir
  content = " "
}

# Keep a local copy of exactly what was uploaded, for troubleshooting.
resource "local_file" "rendered_bootstrap" {
  for_each = local.firewalls

  filename        = "${path.module}/.rendered/${each.value.name}-bootstrap.xml"
  content         = local.bootstrap_renders[each.key].bootstrap_xml
  file_permission = "0600"
}
