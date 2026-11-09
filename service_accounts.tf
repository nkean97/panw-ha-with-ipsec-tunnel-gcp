###############################################################################
# Service accounts
#
# The firewalls need only to read their bootstrap bucket at first boot (and
# may write logs and metrics). Failover is driven by load-balancer health
# checks, so unlike an API-driven design the firewalls hold NO permission to
# change routes or addresses.
###############################################################################

resource "google_service_account" "fw" {
  account_id   = "${var.name_prefix}-fw"
  display_name = "VM-Series HA pair (${var.name_prefix})"
  description  = "Bootstrap read for the VM-Series HA pair"
}

# Per-bucket read access is granted in bootstrap.tf.
resource "google_project_iam_member" "fw_logging" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.fw.email}"
}

resource "google_project_iam_member" "fw_monitoring" {
  project = var.project_id
  role    = "roles/monitoring.metricWriter"
  member  = "serviceAccount:${google_service_account.fw.email}"
}

###############################################################################
# Test workloads: a service account with no roles beyond writing logs. They
# are reached over IAP TCP forwarding with OS Login, so no SSH keys are kept.
###############################################################################

resource "google_service_account" "workload" {
  count = var.deploy_test_workloads ? 1 : 0

  account_id   = "${var.name_prefix}-workload"
  display_name = "Test workloads (${var.name_prefix})"
}

resource "google_project_iam_member" "workload_logging" {
  count = var.deploy_test_workloads ? 1 : 0

  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.workload[0].email}"
}
