###############################################################################
# Test workloads
#
# One Debian VM per spoke VPC, one per zone, with no external IP. Their only
# path to the internet, to each other and to the branch is the default route
# imported from the trust VPC: the active firewall. Administration is over
# Identity-Aware Proxy TCP forwarding with OS Login (gcloud compute ssh
# --tunnel-through-iap), which reaches the VM directly and needs no firewall.
###############################################################################

resource "google_compute_instance" "workload" {
  count = var.deploy_test_workloads ? length(local.workload_cidrs) : 0

  name         = "${var.name_prefix}-workload-${["a", "b"][count.index]}"
  zone         = local.zones[count.index]
  machine_type = var.workload_machine_type

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.spoke[count.index].id
    network_ip = cidrhost(local.workload_cidrs[count.index], var.host_index)
  }

  # Test web server on :80 showing this VM's private IP, name and zone from
  # the metadata server. Python ships with Debian, so nothing is downloaded:
  # at first boot the firewalls are usually not passing traffic yet.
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

  # debian-12 tracks the newest image; without this every image release would
  # rebuild the test workloads on the next apply.
  lifecycle {
    ignore_changes = [boot_disk[0].initialize_params[0].image]
  }

  depends_on = [
    google_compute_instance.fw,
    google_compute_network_peering.spoke_a_to_trust,
    google_compute_network_peering.spoke_b_to_trust,
  ]
}
