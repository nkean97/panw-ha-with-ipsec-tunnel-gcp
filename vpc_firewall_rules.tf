###############################################################################
# VPC firewall rules (security VPC networks)
#
# Note on untrust: it is intentionally permissive inbound. The firewall itself
# is the enforcement point for that interface -- putting a second, stricter
# filter in front of it would silently drop traffic you expect PAN-OS to see.
# Every other network is tight. Egress is allowed by Google Cloud's implied
# egress rule, so only ingress rules are defined.
###############################################################################

# ---- Management ------------------------------------------------------------
resource "google_compute_firewall" "mgmt_admin" {
  count = length(var.mgmt_allowed_cidrs) > 0 ? 1 : 0

  name          = "${var.name_prefix}-mgmt-admin"
  network       = google_compute_network.hub["mgmt"].id
  description   = "PAN-OS web UI / XML API and CLI"
  source_ranges = var.mgmt_allowed_cidrs

  allow {
    protocol = "tcp"
    ports    = ["443", "22"]
  }
}

resource "google_compute_firewall" "mgmt_admin_workstation" {
  count = length(var.admin_workstation_cidrs) > 0 ? 1 : 0

  name          = "${var.name_prefix}-mgmt-admin-workstation"
  network       = google_compute_network.hub["mgmt"].id
  description   = "Admin Workstation"
  source_ranges = var.admin_workstation_cidrs

  allow {
    protocol = "all"
  }
}

# HA1 control link runs over the management interface and peers with the
# other node's management IP. HA1: TCP 28769 (clear) and 28260 (encrypted),
# plus ICMP for the heartbeat.
resource "google_compute_firewall" "mgmt_ha1" {
  name          = "${var.name_prefix}-mgmt-ha1"
  network       = google_compute_network.hub["mgmt"].id
  description   = "HA1 control link and heartbeat between the pair"
  source_ranges = [local.subnet_cidrs["mgmt"]]

  allow {
    protocol = "tcp"
    ports    = ["28260", "28769"]
  }

  allow {
    protocol = "icmp"
  }
}

# ---- HA2 data link ---------------------------------------------------------
# HA2 transport is `udp` (port 29281) rather than the default IP protocol 99,
# which VPC firewall rules handle less cleanly.
resource "google_compute_firewall" "ha2" {
  name          = "${var.name_prefix}-ha2"
  network       = google_compute_network.hub["ha2"].id
  description   = "HA2 session-state sync (UDP transport) and keep-alive"
  source_ranges = [local.subnet_cidrs["ha2"]]

  allow {
    protocol = "udp"
    ports    = ["29281"]
  }

  allow {
    protocol = "icmp"
  }
}

# ---- Untrust ---------------------------------------------------------------
# Covers the external NLB's health-check probes too.
resource "google_compute_firewall" "untrust_all" {
  name          = "${var.name_prefix}-untrust-all"
  network       = google_compute_network.hub["untrust"].id
  description   = "Inspected by PAN-OS security policy, not by the VPC firewall"
  source_ranges = ["0.0.0.0/0"]

  allow {
    protocol = "all"
  }
}

# ---- Trust -----------------------------------------------------------------
resource "google_compute_firewall" "trust_inside" {
  name          = "${var.name_prefix}-trust-inside"
  network       = google_compute_network.hub["trust"].id
  description   = "Workload traffic (spokes, and the branch over the tunnel) routed to the firewall"
  source_ranges = compact([var.vpc_cidr, var.deploy_branch ? var.branch_vpc_cidr : ""])

  allow {
    protocol = "all"
  }
}

resource "google_compute_firewall" "trust_health_checks" {
  name          = "${var.name_prefix}-trust-health-checks"
  network       = google_compute_network.hub["trust"].id
  description   = "Internal NLB health checks to the firewalls"
  source_ranges = local.hc_ranges_internal

  allow {
    protocol = "tcp"
    ports    = [tostring(local.hc_port)]
  }
}

# ---- Test workloads (spokes) -----------------------------------------------
resource "google_compute_firewall" "spoke_inside" {
  count = length(local.workload_cidrs)

  name        = "${var.name_prefix}-spoke-${["a", "b"][count.index]}-inside"
  network     = google_compute_network.spoke[count.index].id
  description = "Security site (incl. east-west and inbound via the firewall) and the branch over the tunnel"
  # Inbound web requests arrive source-NATed to the firewall's trust IP,
  # which is inside vpc_cidr.
  source_ranges = compact([var.vpc_cidr, var.deploy_branch ? var.branch_vpc_cidr : ""])

  allow {
    protocol = "all"
  }
}

resource "google_compute_firewall" "spoke_iap_ssh" {
  count = length(local.workload_cidrs)

  name          = "${var.name_prefix}-spoke-${["a", "b"][count.index]}-iap-ssh"
  network       = google_compute_network.spoke[count.index].id
  description   = "SSH from Identity-Aware Proxy TCP forwarding"
  source_ranges = [local.iap_range]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}
