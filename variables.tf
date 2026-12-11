###############################################################################
# General
###############################################################################

variable "project_id" {
  description = "Google Cloud project ID to deploy into. Required: export TF_VAR_project_id in your shell (keeps it out of every file here), or set it in the git-ignored terraform.tfvars."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "project_id must be a Google Cloud project ID (6-30 characters: lower-case letters, digits, hyphens)."
  }
}

variable "region" {
  description = "Google Cloud region to deploy into."
  type        = string
  default     = "us-central1"
}

variable "zones" {
  description = "Exactly two zones in var.region. FW-A lands in [0], FW-B in [1]."
  type        = list(string)
  default     = ["us-central1-a", "us-central1-b"]

  validation {
    condition     = length(var.zones) == 2 && var.zones[0] != var.zones[1]
    error_message = "Active/Passive HA requires exactly two different zones."
  }
}

variable "name_prefix" {
  description = "Prefix applied to every resource name. Lower case letters, digits and hyphens."
  type        = string
  default     = "panw-ha"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,14}$", var.name_prefix))
    error_message = "name_prefix must start with a letter, use only a-z, 0-9 and '-', and be at most 15 characters (service account IDs are limited to 30)."
  }
}

variable "labels" {
  description = "Additional labels applied to all resources."
  type        = map(string)
  default     = {}
}

###############################################################################
# Networking
###############################################################################

variable "vpc_cidr" {
  description = <<-EOT
    Address space of the security site. Every hub subnet (mgmt, ha2, untrust,
    trust and the two workload spokes) is carved out of it, and it is the
    range the branch routes into the IPsec tunnel.
  EOT
  type        = string
  default     = "10.100.0.0/16"
}

# Subnet layout is derived from vpc_cidr via cidrsubnet() in vpc.tf, so these
# are offsets (the 3rd octet) rather than hardcoded CIDRs. Google Cloud
# subnets are regional, so each role has ONE subnet shared by both firewalls.
variable "subnet_offsets" {
  description = "/24 offsets within vpc_cidr for the firewall subnets (one regional subnet per role)."
  type        = map(number)
  default = {
    mgmt    = 0
    ha2     = 1
    untrust = 2
    trust   = 3
  }
}

variable "workload_offsets" {
  description = "/24 offsets within vpc_cidr for the two workload spoke VPCs. Index 0 = spoke A (zones[0]), 1 = spoke B (zones[1])."
  type        = list(number)
  default     = [20, 21]

  validation {
    condition     = length(var.workload_offsets) == 2
    error_message = "workload_offsets must have exactly two entries."
  }
}

variable "host_index" {
  description = "Host octet for FW-A's interface IPs (e.g. 10.100.2.10). FW-B uses host_index + 1."
  type        = number
  default     = 10
}

variable "trust_lb_host_index" {
  description = "Host octet of the internal load balancer in the trust subnet (the workloads' next hop)."
  type        = number
  default     = 100
}

variable "mgmt_allowed_cidrs" {
  description = <<-EOT
    CIDRs allowed to reach the firewall MANAGEMENT interfaces (HTTPS/SSH) and
    the PAN-OS permitted-ip list. Leave empty to auto-detect your current
    public IP (deploy.sh writes it into terraform.tfvars).

    Setting this to ["0.0.0.0/0"] opens the management plane to the whole
    internet. That is a deliberate, supported choice for a short-lived lab --
    it also makes PAN-OS drop its permitted-ip list entirely, which removes a
    whole class of "the GUI loads but the API is silently blackholed" problems
    when your egress IP is dynamic or a rotating NAT pool. Do not do it for
    anything long-lived: narrow it once the pair is up and configured.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition = alltrue([
      for c in var.mgmt_allowed_cidrs : can(cidrnetmask(c))
    ])
    error_message = "Every entry in mgmt_allowed_cidrs must be a valid IPv4 CIDR (e.g. 203.0.113.10/32)."
  }
}

variable "admin_workstation_cidrs" {
  description = <<-EOT
    Sources allowed ALL traffic to the firewall management interfaces (one
    VPC firewall rule, described "Admin Workstation"), not just HTTPS/SSH.
    The default halves together cover all of IPv4: on a rotating corporate
    egress (Prisma Access) the address the firewalls see cannot be predicted
    from the deploying machine. Narrow it to /32s for anything long-lived.
  EOT
  type        = list(string)
  default     = ["0.0.0.0/1", "128.0.0.0/1"]

  validation {
    condition = alltrue([
      for c in var.admin_workstation_cidrs : can(cidrnetmask(c))
    ])
    error_message = "Every entry in admin_workstation_cidrs must be a valid IPv4 CIDR (e.g. 203.0.113.10/32)."
  }
}

###############################################################################
# VM-Series
###############################################################################

variable "license_type" {
  description = "byol | bundle1 | bundle2 | bundle3. Selects the VM-Series image family in paloaltonetworksgcp-public."
  type        = string
  default     = "byol"

  validation {
    condition     = contains(["byol", "bundle1", "bundle2", "bundle3"], var.license_type)
    error_message = "license_type must be one of: byol, bundle1, bundle2, bundle3."
  }
}

variable "panos_auth_codes" {
  description = <<-EOT
    BYOL authorisation code(s) from the Palo Alto CSP, one per line. Written to
    license/authcodes in each bootstrap bucket so each firewall self-licenses
    on first boot. Used when license_type = "byol"; ignored otherwise.

    Set this in terraform.tfvars (git-ignored), never here. Both firewalls
    bootstrap from the same code, which is how a VM-Series HA pair is normally
    entitled -- the auth code must cover two instances.
  EOT
  type        = string
  default     = ""
  sensitive   = true
}

variable "panos_version" {
  description = <<-EOT
    PAN-OS release of the VM-Series image, e.g. 12.2.3 -> image
    vmseries-flex-<license_type>-1223. The quantum-safe IPsec tunnel needs
    12.2.3 or later: ML-KEM (FIPS 203) first appears in 12.1, and Palo Alto
    requires 12.2.3+ for the PQ KEM / PQ PPK gateway options this build sets.
  EOT
  type        = string
  default     = "12.2.3"

  validation {
    # 12.2.3+, 12.3+ ... or 13+ (a trailing -hN hotfix suffix is fine).
    condition     = can(regex("^(12\\.2\\.([3-9]|[1-9][0-9])|12\\.([3-9]|[1-9][0-9])\\.[0-9]+|(1[3-9]|[2-9][0-9])\\.[0-9]+\\.[0-9]+)", var.panos_version))
    error_message = "panos_version must be 12.2.3 or later: the quantum-safe IPsec tunnel (ML-KEM + PPK) is not available on older releases."
  }
}

variable "panos_config_version" {
  description = <<-EOT
    Schema version stamped into bootstrap.xml (<config version="...">). Must
    match the PAN-OS major.minor of the image, or the device rejects the
    config on load. Keep in sync with panos_version.
  EOT
  type        = string
  default     = "12.2.0"
}

variable "image" {
  description = "Explicit VM-Series image (self link or project/name). Overrides the license_type/panos_version lookup when set."
  type        = string
  default     = ""
}

variable "machine_type" {
  description = <<-EOT
    Compute Engine machine type for the firewalls. Must allow >= 4 NICs
    (Google Cloud allows one NIC per vCPU, up to 8 at 8+ vCPUs).

    Sized for the VM-700 model, which PAN-OS requires to have 16 vCPUs and
    56 GiB of memory. n2-standard-16 (16 vCPU / 64 GiB) clears both. The
    VM-Series model itself comes from the capacity auth code, not from
    anything set here -- but if the VM is smaller than the licensed model,
    PAN-OS refuses the license and the management plane never finishes
    coming up.

    Dropping to a smaller model later means changing BOTH this and the auth
    code: n2-standard-4 (4 vCPU / 16 GiB) suits VM-300, n2-standard-8 VM-500.
  EOT
  type        = string
  default     = "n2-standard-16"
}

variable "boot_disk_size" {
  description = "Boot disk size in GB. PAN-OS 10.1+ images require at least 60."
  type        = number
  default     = 60

  validation {
    condition     = var.boot_disk_size >= 60
    error_message = "PAN-OS 10.1+ requires a boot disk of at least 60 GB."
  }
}

variable "boot_disk_type" {
  description = "Boot disk type for the firewalls."
  type        = string
  default     = "pd-ssd"
}

variable "admin_username" {
  description = "PAN-OS superuser created by the bootstrap config."
  type        = string
  default     = "pandmin"

  validation {
    condition     = var.admin_username != "admin"
    error_message = "PAN-OS reserves/limits the literal 'admin' account on VM-Series; pick another name."
  }
}

variable "admin_password" {
  description = <<-EOT
    Password for admin_username. Leave empty and Terraform will generate a
    strong one and store it in ./.secrets/admin_password (chmod 600).
  EOT
  type        = string
  default     = ""
  sensitive   = true
}

variable "ha_group_id" {
  description = "PAN-OS HA group ID. Must match on both peers."
  type        = number
  default     = 10
}

variable "timezone" {
  description = "PAN-OS system timezone."
  type        = string
  default     = "US/Central"
}

###############################################################################
# Traffic inspection
###############################################################################

variable "enable_inbound_dnat" {
  description = <<-EOT
    Publish a workload through the floating IP: scripts/configure.py adds a
    destination-NAT rule (floating IP -> inbound_target_ip) and a matching
    security rule on the active node and syncs them to the passive one. With
    the defaults this is the test web server on the first workload:
    http://<floating_service_ip>/ shows the private IP of the server answering.
  EOT
  type        = bool
  default     = true
}

variable "inbound_target_ip" {
  description = "Private IP the inbound DNAT rule forwards to. Empty = the first test workload."
  type        = string
  default     = ""
}

variable "inbound_service" {
  description = "PAN-OS service object matched by the inbound DNAT rule (service-http = TCP 80, which the test web server listens on)."
  type        = string
  default     = "service-http"
}

variable "deploy_test_workloads" {
  description = "Deploy one test VM per spoke VPC behind the firewall pair (reached over IAP) to validate the data path."
  type        = bool
  default     = true
}

variable "workload_machine_type" {
  description = "Machine type for the test workloads."
  type        = string
  default     = "e2-small"
}

###############################################################################
# Branch site: a third VM-Series in its own VPC networks, IPsec to the HA pair
###############################################################################

variable "deploy_branch" {
  description = <<-EOT
    Build a branch site with a standalone VM-Series and an IPsec tunnel from
    it to the HA pair's floating IP. scripts/configure.py configures the
    tunnel and installs the latest content updates on the branch firewall.
  EOT
  type        = bool
  default     = true
}

variable "branch_vpc_cidr" {
  description = "Address space of the branch site. Must not overlap vpc_cidr: it is routed over the tunnel."
  type        = string
  default     = "10.200.0.0/16"

  validation {
    condition     = can(cidrnetmask(var.branch_vpc_cidr))
    error_message = "branch_vpc_cidr must be a valid IPv4 CIDR."
  }
}

variable "branch_zone" {
  description = "Zone for the branch firewall and its workload. Empty = zones[0]."
  type        = string
  default     = ""
}

variable "branch_machine_type" {
  description = <<-EOT
    Machine type for the branch firewall. Empty = machine_type. Must be at
    least as large as the VM-Series model its auth code licenses (see
    machine_type).
  EOT
  type        = string
  default     = ""
}

variable "branch_auth_codes" {
  description = <<-EOT
    BYOL auth code for the branch firewall. Empty = reuse panos_auth_codes,
    which then has to cover three instances. Set in terraform.tfvars only.
  EOT
  type        = string
  default     = ""
  sensitive   = true
}

variable "ipsec_psk" {
  description = <<-EOT
    IKE pre-shared key for the branch tunnel. Leave empty to generate one into
    ./.secrets/ipsec_psk. Letters and digits only: it is sent inside XML.
  EOT
  type        = string
  default     = ""
  sensitive   = true

  validation {
    condition     = can(regex("^[A-Za-z0-9]*$", var.ipsec_psk))
    error_message = "ipsec_psk may contain only letters and digits."
  }
}

variable "ipsec_ppk" {
  description = <<-EOT
    RFC 8784 post-quantum pre-shared key (PPK) for the branch tunnel, mixed
    into the IKEv2 keys alongside the ML-KEM exchanges. Leave empty to
    generate a 256-bit one into ./.secrets/ipsec_ppk. If set: 64-128 hex
    characters (256-512 bits), identical on every firewall.
  EOT
  type        = string
  default     = ""
  sensitive   = true

  validation {
    condition     = var.ipsec_ppk == "" || can(regex("^[0-9A-Fa-f]{64,128}$", var.ipsec_ppk))
    error_message = "ipsec_ppk must be empty (generate one) or 64-128 hex characters."
  }
}

variable "tunnel_cidr" {
  description = "/30 for the tunnel interfaces: .1 on the HA pair, .2 on the branch (tunnel monitoring pings the other end)."
  type        = string
  default     = "169.254.100.0/30"
}
