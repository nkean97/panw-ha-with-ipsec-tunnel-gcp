###############################################################################
# Load balancers: how traffic follows the active firewall
#
#   external passthrough NLB  floating IP (all protocols, all ports) -> nic0
#   internal passthrough NLB  10.x.3.100, next hop of 0.0.0.0/0 in trust -> nic2
#
# Both firewalls are backends of both load balancers. Each health check opens
# TCP 443 to the load balancer's own address, which each firewall carries on
# a loopback interface (loopback.1 = floating IP, loopback.2 = internal NLB
# IP) with an interface management profile that answers HTTPS. A passive
# PAN-OS node's dataplane does not answer, so only the active node is healthy
# and both load balancers send everything to it. On failover the new active
# node starts answering and the old one stops: no API calls, no route edits.
#
# Passthrough means no address translation: packets reach the firewall with
# the floating IP still as their destination, which is why the PAN-OS NAT
# rules and the IKE gateway use the floating IP itself.
###############################################################################

# One unmanaged instance group per firewall (instance groups are zonal).
resource "google_compute_instance_group" "fw" {
  for_each = local.firewalls

  name = "${each.value.name}-ig"
  zone = each.value.zone
}

# Membership is its own resource, rebuilt whenever its firewall is. With the
# instance listed inside the group instead, replacing a firewall
# (terraform apply -replace=...) left both groups EMPTY: deleting the old VM
# drops it from the group, and the in-place update never added the new one,
# so both load balancers had no backends.
resource "google_compute_instance_group_membership" "fw" {
  for_each = local.firewalls

  zone           = each.value.zone
  instance_group = google_compute_instance_group.fw[each.key].name
  instance       = google_compute_instance.fw[each.key].self_link

  lifecycle {
    replace_triggered_by = [google_compute_instance.fw[each.key].id]
  }
}

locals {
  # Detection takes check_interval x unhealthy_threshold = about 6 s.
  health_check = {
    check_interval_sec  = 3
    timeout_sec         = 2
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

# ---- External: the floating IP ---------------------------------------------
resource "google_compute_region_health_check" "untrust" {
  name   = "${var.name_prefix}-untrust-hc"
  region = var.region

  check_interval_sec  = local.health_check.check_interval_sec
  timeout_sec         = local.health_check.timeout_sec
  healthy_threshold   = local.health_check.healthy_threshold
  unhealthy_threshold = local.health_check.unhealthy_threshold

  tcp_health_check {
    port = local.hc_port
  }

  log_config {
    enable = true
  }
}

resource "google_compute_region_backend_service" "untrust" {
  name                  = "${var.name_prefix}-untrust"
  region                = var.region
  load_balancing_scheme = "EXTERNAL"
  protocol              = "UNSPECIFIED" # L3_DEFAULT: TCP, UDP, ESP, ICMP, ...
  health_checks         = [google_compute_region_health_check.untrust.id]

  dynamic "backend" {
    for_each = google_compute_instance_group.fw
    content {
      group          = backend.value.id
      balancing_mode = "CONNECTION"
    }
  }

  # Move existing flows off a node the moment it turns unhealthy, rather than
  # pinning them to the old active firewall.
  connection_tracking_policy {
    connection_persistence_on_unhealthy_backends = "NEVER_PERSIST"
  }

  # Draining applies only when a firewall is REMOVED from its instance group
  # (rebuild, teardown), not to health-check failover. The 300 s default made
  # every teardown wait five minutes per firewall.
  connection_draining_timeout_sec = 10
}

resource "google_compute_forwarding_rule" "untrust" {
  name                  = "${var.name_prefix}-floating-ip"
  region                = var.region
  load_balancing_scheme = "EXTERNAL"
  ip_address            = google_compute_address.floating.address
  ip_protocol           = "L3_DEFAULT"
  all_ports             = true
  backend_service       = google_compute_region_backend_service.untrust.id
}

# ---- Internal: the workloads' next hop -------------------------------------
resource "google_compute_address" "trust_lb" {
  name         = "${var.name_prefix}-trust-lb"
  region       = var.region
  address_type = "INTERNAL"
  subnetwork   = google_compute_subnetwork.hub["trust"].id
  address      = local.trust_lb_ip
}

resource "google_compute_region_health_check" "trust" {
  name   = "${var.name_prefix}-trust-hc"
  region = var.region

  check_interval_sec  = local.health_check.check_interval_sec
  timeout_sec         = local.health_check.timeout_sec
  healthy_threshold   = local.health_check.healthy_threshold
  unhealthy_threshold = local.health_check.unhealthy_threshold

  tcp_health_check {
    port = local.hc_port
  }

  log_config {
    enable = true
  }
}

resource "google_compute_region_backend_service" "trust" {
  name                  = "${var.name_prefix}-trust"
  region                = var.region
  load_balancing_scheme = "INTERNAL"
  # TCP, not UNSPECIFIED (L3_DEFAULT): Google Cloud rejects an L3_DEFAULT
  # forwarding rule as a route's next hop. Used as a next hop, the internal
  # NLB forwards every protocol (TCP, UDP, ICMP, ...) whatever this says.
  protocol = "TCP"
  # Selects nic2 (trust) on the backends, whose instance groups are on nic0.
  network       = google_compute_network.hub["trust"].id
  health_checks = [google_compute_region_health_check.trust.id]

  dynamic "backend" {
    for_each = google_compute_instance_group.fw
    content {
      group          = backend.value.id
      balancing_mode = "CONNECTION"
    }
  }

  connection_tracking_policy {
    connection_persistence_on_unhealthy_backends = "NEVER_PERSIST"
  }

  # Draining applies only when a firewall is REMOVED from its instance group
  # (rebuild, teardown), not to health-check failover. The 300 s default made
  # every teardown wait five minutes per firewall.
  connection_draining_timeout_sec = 10
}

resource "google_compute_forwarding_rule" "trust" {
  name                  = "${var.name_prefix}-trust-lb"
  region                = var.region
  load_balancing_scheme = "INTERNAL"
  ip_address            = google_compute_address.trust_lb.address
  ip_protocol           = "TCP" # see the backend service; all protocols as a next hop
  all_ports             = true
  network               = google_compute_network.hub["trust"].id
  subnetwork            = google_compute_subnetwork.hub["trust"].id
  backend_service       = google_compute_region_backend_service.trust.id
}
