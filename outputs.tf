###############################################################################
# Outputs
###############################################################################

output "firewall_management_urls" {
  description = "PAN-OS web UI / XML API endpoints."
  value       = { for k, fw in local.firewalls : fw.name => "https://${google_compute_address.mgmt_public[k].address}" }
}

output "firewall_management_ips" {
  description = "Public management IPs, keyed by firewall name."
  value       = { for k, fw in local.firewalls : fw.name => google_compute_address.mgmt_public[k].address }
}

output "firewall_private_mgmt_ips" {
  description = "Private management IPs (these are the HA1 peer addresses)."
  value       = { for k, fw in local.firewalls : fw.name => local.fw_ips["mgmt"][fw.index] }
}

output "admin_username" {
  description = "PAN-OS superuser."
  value       = var.admin_username
}

output "admin_password_file" {
  description = "Local file containing the PAN-OS admin password (mode 0600)."
  value       = local_sensitive_file.admin_password.filename
}

output "ssh_private_key_file" {
  description = "Local SSH private key for the PAN-OS admin account (mode 0600)."
  value       = local_sensitive_file.ssh_key.filename
}

output "floating_service_ip" {
  description = <<-EOT
    The public IP that follows the active firewall (external passthrough NLB):
    inbound/published address, fixed IPsec tunnel endpoint, and the egress
    (SNAT) address.
  EOT
  value       = google_compute_address.floating.address
}

output "trust_lb_ip" {
  description = "Internal NLB address: the next hop of the workloads' default route."
  value       = local.trust_lb_ip
}

output "backend_services" {
  description = "The two load balancers' backend services. Their health shows which firewall is active."
  value = {
    untrust = google_compute_region_backend_service.untrust.name
    trust   = google_compute_region_backend_service.trust.name
  }
}

output "project_id" {
  description = "Project the stack is deployed in."
  value       = var.project_id
}

output "region" {
  description = "Region the stack is deployed in."
  value       = var.region
}

output "networks" {
  description = "Security site VPC networks, keyed by role."
  value = merge(
    { for k, n in google_compute_network.hub : k => n.name },
    { for i, n in google_compute_network.spoke : "spoke-${["a", "b"][i]}" => n.name },
  )
}

output "bootstrap_buckets" {
  description = "Cloud Storage buckets holding the bootstrap packages, keyed by firewall name."
  value = merge(
    { for k, fw in local.firewalls : fw.name => google_storage_bucket.bootstrap[k].name },
    var.deploy_branch ? { (local.branch_name) = google_storage_bucket.branch_bootstrap[0].name } : {},
  )
}

output "image" {
  description = "VM-Series image in use."
  value       = local.image
}

output "workload_instances" {
  description = "Test workloads as name => zone (connect with: gcloud compute ssh <name> --zone <zone> --tunnel-through-iap)."
  value       = { for w in google_compute_instance.workload : w.name => w.zone }
}

output "workload_private_ips" {
  description = "Test workload private IPs."
  value       = [for w in google_compute_instance.workload : w.network_interface[0].network_ip]
}

# Consumed by scripts/configure.py so the post-deploy step needs no arguments.
output "configure_inputs" {
  description = "Everything scripts/configure.py needs, as one JSON blob."
  sensitive   = true
  value = {
    project_id     = var.project_id
    region         = var.region
    admin_username = var.admin_username
    admin_password = local.effective_admin_password
    ha_group_id    = var.ha_group_id
    floating_ip    = google_compute_address.floating.address
    trust_lb_ip    = local.trust_lb_ip
    backend_services = {
      untrust = google_compute_region_backend_service.untrust.name
      trust   = google_compute_region_backend_service.trust.name
    }
    inbound = {
      enabled   = local.inbound_dnat_enabled
      target_ip = local.inbound_target_ip
      service   = var.inbound_service
    }
    firewalls = {
      for k, fw in local.firewalls : fw.name => {
        mgmt_public_ip       = google_compute_address.mgmt_public[k].address
        mgmt_private_ip      = local.fw_ips["mgmt"][fw.index]
        peer_mgmt_private_ip = local.fw_ips["mgmt"][1 - fw.index]
        instance_name        = google_compute_instance.fw[k].name
        zone                 = fw.zone
        untrust_cidr         = local.subnet_cidrs["untrust"]
        trust_cidr           = local.subnet_cidrs["trust"]
        device_priority      = fw.device_priority
      }
    }
    workloads = [
      for w in google_compute_instance.workload : {
        name = w.name
        zone = w.zone
        ip   = w.network_interface[0].network_ip
      }
    ]
    # Branch firewall and the IPsec tunnel to it; null when deploy_branch = false.
    branch = var.deploy_branch ? {
      name           = local.branch_name
      mgmt_public_ip = google_compute_address.branch_public["mgmt"].address
      zone           = local.branch_zone
      workload = local.branch_workload_enabled == 1 ? {
        name = google_compute_instance.branch_workload[0].name
        zone = google_compute_instance.branch_workload[0].zone
        ip   = google_compute_instance.branch_workload[0].network_interface[0].network_ip
      } : null
    } : null
    vpn = var.deploy_branch ? {
      psk              = local.effective_ipsec_psk
      ppk              = local.effective_ipsec_ppk
      hub_public_ip    = google_compute_address.floating.address
      branch_public_ip = google_compute_address.branch_public["untrust"].address
      hub_cidr         = var.vpc_cidr
      branch_cidr      = var.branch_vpc_cidr
      # Where each firewall's own IKE packets come from: the pair sends from
      # the floating IP itself (loopback.1); the branch from its private
      # untrust address, which Google Cloud NATs to its public IP.
      branch_untrust_cidr = local.branch_subnet_cidrs["untrust"]
      tunnel_cidr         = var.tunnel_cidr
      hub_tunnel_ip       = local.hub_tunnel_ip
      branch_tunnel_ip    = local.branch_tunnel_ip
    } : null
  }
}

###############################################################################
# Branch site
###############################################################################

output "branch_firewall_management_url" {
  description = "Branch firewall web UI / XML API."
  value       = var.deploy_branch ? "https://${google_compute_address.branch_public["mgmt"].address}" : null
}

output "branch_tunnel_public_ip" {
  description = "Branch firewall's IPsec endpoint (its untrust public IP). The pair's end is floating_service_ip."
  value       = var.deploy_branch ? google_compute_address.branch_public["untrust"].address : null
}

output "branch_workload_instance" {
  description = "Branch test workload (gcloud compute ssh <name> --zone <zone> --tunnel-through-iap)."
  value       = local.branch_workload_enabled == 1 ? { name = google_compute_instance.branch_workload[0].name, zone = google_compute_instance.branch_workload[0].zone } : null
}

output "branch_workload_private_ip" {
  description = "Branch test workload private IP. From a pair workload: curl http://<this>/ip"
  value       = local.branch_workload_enabled == 1 ? google_compute_instance.branch_workload[0].network_interface[0].network_ip : null
}

output "ipsec_psk_file" {
  description = "Local file containing the IKE pre-shared key (mode 0600)."
  value       = var.deploy_branch ? local_sensitive_file.ipsec_psk[0].filename : null
}

output "ipsec_ppk_file" {
  description = "Local file containing the post-quantum pre-shared key, RFC 8784 PPK (mode 0600)."
  value       = var.deploy_branch ? local_sensitive_file.ipsec_ppk[0].filename : null
}
