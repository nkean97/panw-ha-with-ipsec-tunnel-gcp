###############################################################################
# VM-Series firewalls: addresses, instances
###############################################################################

# NIC order is what maps the Google Cloud interfaces onto PAN-OS names. With
# the management-interface swap (init-cfg.txt) it is:
#   nic0 = ethernet1/1 (untrust)   nic1 = management
#   nic2 = ethernet1/2 (trust)     nic3 = ethernet1/3 (HA2)
locals {
  fw_nic_order = ["untrust", "mgmt", "trust", "ha2"]
}

###############################################################################
# Addresses
#
#  - mgmt: one static external IP per node, for admin access, licensing and
#    content updates.
#  - floating: ONE static external IP, the front end of the external
#    passthrough NLB. It is the published address, the egress (SNAT) address
#    and the IPsec tunnel endpoint, and it always reaches the active node,
#    because only the active node passes the NLB's health check.
#  - Every NIC IP is reserved too, so a rebuilt firewall keeps its addresses.
###############################################################################

resource "google_compute_address" "mgmt_public" {
  for_each = local.firewalls

  name   = "${each.value.name}-mgmt-public"
  region = var.region
}

resource "google_compute_address" "floating" {
  name        = "${var.name_prefix}-floating-ip"
  region      = var.region
  description = "Floating service IP: external NLB front end, follows the active firewall"
}

resource "google_compute_address" "fw_internal" {
  for_each = {
    for pair in setproduct(keys(local.firewalls), local.fw_nic_order) :
    "${pair[0]}-${pair[1]}" => { fw_key = pair[0], role = pair[1] }
  }

  name         = "${local.firewalls[each.value.fw_key].name}-${each.value.role}"
  region       = var.region
  address_type = "INTERNAL"
  subnetwork   = google_compute_subnetwork.hub[each.value.role].id
  address      = local.fw_ips[each.value.role][local.firewalls[each.value.fw_key].index]
}

###############################################################################
# Instances
###############################################################################

resource "google_compute_instance" "fw" {
  for_each = local.firewalls

  name           = each.value.name
  zone           = each.value.zone
  machine_type   = var.machine_type
  can_ip_forward = true # forwards traffic for addresses that are not its own

  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image = local.image
      size  = var.boot_disk_size
      type  = var.boot_disk_type
    }
  }

  dynamic "network_interface" {
    for_each = local.fw_nic_order
    content {
      subnetwork = google_compute_subnetwork.hub[network_interface.value].id
      network_ip = google_compute_address.fw_internal["${each.key}-${network_interface.value}"].address

      # Only management has a public IP of its own. The untrust side is
      # reached through the floating IP (external NLB).
      dynamic "access_config" {
        for_each = network_interface.value == "mgmt" ? [1] : []
        content {
          nat_ip = google_compute_address.mgmt_public[each.key].address
        }
      }
    }
  }

  metadata = {
    # Points the firewall at its own bootstrap bucket.
    vmseries-bootstrap-gce-storagebucket = google_storage_bucket.bootstrap[each.key].name
    mgmt-interface-swap                  = "enable"
    serial-port-enable                   = "true"
    ssh-keys                             = local.ssh_keys_metadata
  }

  service_account {
    email  = google_service_account.fw.email
    scopes = ["cloud-platform"]
  }

  labels = {
    ha-role  = each.value.device_priority == 50 ? "primary" : "secondary"
    ha-group = tostring(var.ha_group_id)
  }

  # The bootstrap package must be fully uploaded, and readable, before the
  # instance boots and tries to read it.
  depends_on = [
    google_storage_bucket_object.init_cfg,
    google_storage_bucket_object.bootstrap_xml,
    google_storage_bucket_object.authcodes,
    google_storage_bucket_object.empty_dirs,
    google_storage_bucket_iam_member.fw_bootstrap_read,
    google_project_iam_member.vmseries,
  ]

  lifecycle {
    # The bootstrap is read only at first boot. A newer image release must
    # not rebuild a running pair; replace the instances deliberately instead.
    ignore_changes = [boot_disk[0].initialize_params[0].image]
  }
}
