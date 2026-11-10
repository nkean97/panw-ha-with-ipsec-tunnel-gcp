###############################################################################
# Service accounts
#
# Failover is driven by load-balancer health checks, so unlike an API-driven
# design the firewalls hold NO permission to change routes or addresses: every
# project role below is read-only or write-to-logs/metrics.
###############################################################################

resource "google_service_account" "fw" {
  account_id   = "${var.name_prefix}-fw"
  display_name = "VM-Series HA pair (${var.name_prefix})"
  description  = "VM-Series HA pair: bootstrap read, logs and metrics"
}

locals {
  # The project roles Palo Alto Networks' own Google Cloud Terraform modules
  # give a VM-Series service account. Trimmed to logging and metrics only, all
  # three firewalls came up on factory configuration: the VM-Series plugin
  # reads project and compute details during first-boot initialisation, and
  # bootstrap never completed. Per-bucket read access is in bootstrap.tf and
  # branch.tf.
  vmseries_project_roles = [
    "roles/compute.networkViewer",
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
    "roles/monitoring.viewer",
    "roles/viewer",
    "roles/stackdriver.accounts.viewer",
    "roles/stackdriver.resourceMetadata.writer",
  ]

  # "<service account key>|<role>" => member, for the pair and the branch.
  vmseries_role_bindings = merge(
    { for r in local.vmseries_project_roles : "fw|${r}" => "serviceAccount:${google_service_account.fw.email}" },
    var.deploy_branch ? {
      for r in local.vmseries_project_roles : "branch|${r}" => "serviceAccount:${google_service_account.branch_fw[0].email}"
    } : {},
  )
}

resource "google_project_iam_member" "vmseries" {
  for_each = local.vmseries_role_bindings

  project = var.project_id
  role    = split("|", each.key)[1]
  member  = each.value
}

# Earlier versions declared these bindings one by one; keep them in place.
moved {
  from = google_project_iam_member.fw_logging
  to   = google_project_iam_member.vmseries["fw|roles/logging.logWriter"]
}

moved {
  from = google_project_iam_member.fw_monitoring
  to   = google_project_iam_member.vmseries["fw|roles/monitoring.metricWriter"]
}

moved {
  from = google_project_iam_member.branch_fw_logging[0]
  to   = google_project_iam_member.vmseries["branch|roles/logging.logWriter"]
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
