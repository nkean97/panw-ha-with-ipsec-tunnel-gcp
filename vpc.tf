###############################################################################
# VPC networks, subnets, routes
#
# One VPC network per firewall NIC (Google Cloud requires each NIC of a VM to
# be in a different network), plus two workload spokes:
#
#   untrust  nic0  internet side; the external NLB (floating IP) lands here
#   mgmt     nic1  management, HA1, licensing and content updates
#   trust    nic2  inside; the internal NLB (workload next hop) lands here
#   ha2      nic3  HA2 session-state sync
#   spoke-a/b      test workloads, peered to trust
#
# Hub and spoke: the trust VPC exports its default route (next hop = the
# internal NLB) to both spokes over VPC peering. Peering is not transitive, so
# spoke A has no route to spoke B except that default route: east-west
# traffic between the spokes goes through the active firewall.
###############################################################################

resource "google_compute_network" "hub" {
  for_each = local.subnet_cidrs

  name                    = "${var.name_prefix}-${each.key}"
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"
}

resource "google_compute_subnetwork" "hub" {
  for_each = local.subnet_cidrs

  name          = "${var.name_prefix}-${each.key}"
  network       = google_compute_network.hub[each.key].id
  region        = var.region
  ip_cidr_range = each.value

  # The test workloads have no external IPs; this keeps Google APIs reachable
  # from the firewalls' subnets without depending on the dataplane.
  private_ip_google_access = true
}

# ---------------------------------------------------------------------------
# Workload spokes. No default internet route: their only way out is the
# default route imported from the trust VPC, i.e. the firewall pair.
# ---------------------------------------------------------------------------
resource "google_compute_network" "spoke" {
  count = length(local.workload_cidrs)

  name                            = "${var.name_prefix}-spoke-${["a", "b"][count.index]}"
  auto_create_subnetworks         = false
  routing_mode                    = "REGIONAL"
  delete_default_routes_on_create = true
}

resource "google_compute_subnetwork" "spoke" {
  count = length(local.workload_cidrs)

  name                     = "${var.name_prefix}-spoke-${["a", "b"][count.index]}"
  network                  = google_compute_network.spoke[count.index].id
  region                   = var.region
  ip_cidr_range            = local.workload_cidrs[count.index]
  private_ip_google_access = true
}

# Trust exports its custom routes (the default route via the internal NLB);
# each spoke imports them. Peering operations on one network must not run
# concurrently, so spoke B's peering waits for spoke A's.
resource "google_compute_network_peering" "trust_to_spoke_a" {
  name                 = "${var.name_prefix}-trust-to-spoke-a"
  network              = google_compute_network.hub["trust"].self_link
  peer_network         = google_compute_network.spoke[0].self_link
  export_custom_routes = true
}

resource "google_compute_network_peering" "spoke_a_to_trust" {
  name                 = "${var.name_prefix}-spoke-a-to-trust"
  network              = google_compute_network.spoke[0].self_link
  peer_network         = google_compute_network.hub["trust"].self_link
  import_custom_routes = true

  depends_on = [google_compute_network_peering.trust_to_spoke_a]
}

resource "google_compute_network_peering" "trust_to_spoke_b" {
  name                 = "${var.name_prefix}-trust-to-spoke-b"
  network              = google_compute_network.hub["trust"].self_link
  peer_network         = google_compute_network.spoke[1].self_link
  export_custom_routes = true

  depends_on = [google_compute_network_peering.spoke_a_to_trust]
}

resource "google_compute_network_peering" "spoke_b_to_trust" {
  name                 = "${var.name_prefix}-spoke-b-to-trust"
  network              = google_compute_network.spoke[1].self_link
  peer_network         = google_compute_network.hub["trust"].self_link
  import_custom_routes = true

  depends_on = [google_compute_network_peering.trust_to_spoke_b]
}

###############################################################################
# Routes
#
#  untrust, mgmt -> default internet gateway (created with the network)
#  ha2           -> subnet only
#  trust         -> 0.0.0.0/0 via the internal NLB  <-- exported to the spokes
#
# The internal NLB only forwards to healthy backends, and only the ACTIVE
# firewall passes its health check, so this one route always points at the
# active firewall. Nothing rewrites it on failover.
###############################################################################

resource "google_compute_route" "trust_default" {
  name         = "${var.name_prefix}-trust-default-via-fw"
  network      = google_compute_network.hub["trust"].id
  dest_range   = "0.0.0.0/0"
  next_hop_ilb = google_compute_forwarding_rule.trust.id
  # Beats the network's own default internet route (priority 1000) inside the
  # trust VPC; that route is never exported over peering.
  priority = 100
}
