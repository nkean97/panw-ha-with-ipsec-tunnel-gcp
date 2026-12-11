#!/usr/bin/env bash
#
# Deploy a Palo Alto Networks VM-Series Active/Passive HA pair into new Google
# Cloud VPC networks in us-central1, plus (deploy_branch = true) a branch site
# with a third firewall and an IPsec tunnel to the pair, then configure and
# verify it all.
#
#   ./deploy.sh              plan, confirm, apply, configure, verify
#   ./deploy.sh --plan-only  show the plan and stop
#   ./deploy.sh --yes        skip the confirmation prompt
#   ./deploy.sh --verify     re-run the post-deploy checks only
#
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

TFVARS="terraform.tfvars"
PLAN_ONLY=0
AUTO_APPROVE=0
VERIFY_ONLY=0

for arg in "$@"; do
  case "$arg" in
    --plan-only) PLAN_ONLY=1 ;;
    --yes|-y)    AUTO_APPROVE=1 ;;
    --verify)    VERIFY_ONLY=1 ;;
    -h|--help)   sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)           echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

bold()  { printf '\033[1m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
yellow(){ printf '\033[33m%s\033[0m\n' "$*"; }
red()   { printf '\033[31m%s\033[0m\n' "$*"; }
die()   { red "ERROR: $*"; exit 1; }

# tfvar NAME DEFAULT -> the value of a string or bool variable in terraform.tfvars.
# Anchored to line start: an unanchored "machine_type" also matches
# "workload_machine_type".
tfvar() {
  python3 - "$1" "$2" <<'PY'
import re, sys
name, default = sys.argv[1], sys.argv[2]
try:
    m = re.search(r'^\s*%s\s*=\s*"?([^"\n#]*?)"?\s*(#.*)?$' % re.escape(name),
                  open("terraform.tfvars").read(), re.M)
    print(m.group(1).strip() if m and m.group(1).strip() else default)
except FileNotFoundError:
    print(default)
PY
}

###############################################################################
bold "==> Checking prerequisites"
###############################################################################
for tool in terraform gcloud python3 curl; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is not on PATH"
done
printf '  terraform %s\n' "$(terraform version -json | python3 -c 'import json,sys;print(json.load(sys.stdin)["terraform_version"])')"
printf '  gcloud    %s\n' "$(gcloud version --format='value("Google Cloud SDK")' 2>/dev/null)"
printf '  python3   %s\n' "$(python3 -c 'import platform;print(platform.python_version())')"

# The sha-crypt implementation produces the PAN-OS admin password hash;
# a silent bug there would lock you out of the firewalls.
python3 scripts/sha512_crypt.py --selftest >/dev/null \
  || die "sha512-crypt self-test failed - refusing to build a bootstrap config"
green "  password hashing self-test passed"

###############################################################################
bold "==> Your deployment values (terraform.tfvars)"
###############################################################################
# Everything specific to YOUR deployment stays out of the repo. The Google
# Cloud project comes from the TF_VAR_project_id environment variable (set it
# in your shell profile), which Terraform reads natively. The license auth
# code(s) go in terraform.tfvars, which is git-ignored. On the first run,
# write a starter terraform.tfvars and stop.
if [[ ! -f $TFVARS ]]; then
  MYIP=$(curl -fsS --max-time 10 https://api.ipify.org | tr -d '[:space:]') || MYIP=""
  MGMT_CIDRS=""
  [[ -n "$MYIP" ]] && MGMT_CIDRS="\"$MYIP/32\""
  cat > "$TFVARS" <<EOF
# Your deployment values. This file is git-ignored: never commit it.
# See terraform.tfvars.example for every option.

# The Google Cloud project is NOT set here: export it instead, e.g. in
# ~/.zshrc:   export TF_VAR_project_id="your-project-id"
# (A project_id line here would override the environment variable.)

# REQUIRED for license_type = "byol": your VM-Series auth code from the
# Palo Alto Networks support portal. It must cover three firewalls, or set
# branch_auth_codes separately for the branch.
license_type     = "byol"
panos_auth_codes = "YOUR-AUTH-CODE"

region             = "us-central1"
zones              = ["us-central1-a", "us-central1-b"]
mgmt_allowed_cidrs = [$MGMT_CIDRS]
EOF
  yellow "  Wrote a starter $TFVARS${MYIP:+ (management locked to $MYIP/32)}."
  yellow "  Edit it: set panos_auth_codes; export TF_VAR_project_id; then run ./deploy.sh again."
  exit 1
fi

# The project ID comes from TF_VAR_project_id (preferred: no file in this
# directory holds it) or, failing that, project_id in terraform.tfvars.
# Terraform lets the file override the environment, so refuse a mismatch
# rather than check one project and deploy into the other.
ENV_PROJECT=${TF_VAR_project_id:-}
FILE_PROJECT=$(tfvar project_id "")
[[ "$FILE_PROJECT" != YOUR-PROJECT-ID ]] \
  || die "$TFVARS still has the placeholder project_id = \"YOUR-PROJECT-ID\", which would override
  TF_VAR_project_id. Delete that line, export TF_VAR_project_id=\"<your project ID>\", and re-run."
if [[ -n "$ENV_PROJECT" && -n "$FILE_PROJECT" && "$ENV_PROJECT" != "$FILE_PROJECT" ]]; then
  die "TF_VAR_project_id ($ENV_PROJECT) and project_id in $TFVARS ($FILE_PROJECT) differ.
  Terraform would use the file. Remove the project_id line from $TFVARS to use the environment variable."
fi
PROJECT=${ENV_PROJECT:-$FILE_PROJECT}
[[ -n "$PROJECT" ]] \
  || die "No Google Cloud project set. Add  export TF_VAR_project_id=\"<your project ID>\"  to your
  shell profile (~/.zshrc), open a new terminal, and re-run."
if [[ -n "$ENV_PROJECT" ]]; then
  printf '  project_id from $TF_VAR_project_id\n'
else
  printf '  project_id set in %s\n' "$TFVARS"
fi

###############################################################################
bold "==> Checking Google Cloud access"
###############################################################################
REGION=$(tfvar region us-central1)
NAME_PREFIX=$(tfvar name_prefix panw-ha)

ACCOUNT=$(gcloud config get-value account 2>/dev/null || true)
[[ -n "$ACCOUNT" ]] || die "gcloud is not logged in. Run 'gcloud auth login'."
# Terraform uses Application Default Credentials, which are separate from the
# gcloud CLI login.
gcloud auth application-default print-access-token >/dev/null 2>&1 \
  || die "No Application Default Credentials for Terraform. Run 'gcloud auth application-default login'."
gcloud projects describe "$PROJECT" --format='value(projectId)' >/dev/null 2>&1 \
  || die "$ACCOUNT cannot access project '$PROJECT'. Check TF_VAR_project_id, or 'gcloud auth login' as an account that can."
printf '  account %s\n  project %s\n  region  %s\n' "$ACCOUNT" "$PROJECT" "$REGION"

if [[ $VERIFY_ONLY -eq 1 ]]; then
  bold "==> Running post-deploy verification only"
  exec python3 -u scripts/configure.py --verify-only
fi

###############################################################################
bold "==> Enabling the Google Cloud APIs this build uses"
###############################################################################
# Idempotent; already-enabled services are a no-op.
APIS="compute.googleapis.com storage.googleapis.com iam.googleapis.com iap.googleapis.com oslogin.googleapis.com"
# shellcheck disable=SC2086
gcloud services enable $APIS --project "$PROJECT" \
  || die "Could not enable the required APIs ($APIS)."
green "  compute, storage, iam, iap, oslogin enabled"

###############################################################################
bold "==> Checking the VM-Series image"
###############################################################################
LICENSE_TYPE=$(tfvar license_type byol)
PANOS_VERSION=$(tfvar panos_version 12.2.3)
IMAGE_OVERRIDE=$(tfvar image "")
case "$LICENSE_TYPE" in
  byol|bundle1|bundle2|bundle3) ;;
  *) die "unknown license_type '$LICENSE_TYPE' (expected byol, bundle1, bundle2 or bundle3)" ;;
esac
if [[ -n "$IMAGE_OVERRIDE" ]]; then
  printf '  image %s (explicit override)\n' "$IMAGE_OVERRIDE"
else
  IMAGE="vmseries-flex-${LICENSE_TYPE}-${PANOS_VERSION//./}"
  gcloud compute images describe "$IMAGE" --project paloaltonetworksgcp-public \
    --format='value(name)' >/dev/null 2>&1 \
    || die "No VM-Series image '$IMAGE' in paloaltonetworksgcp-public. List releases with:
    gcloud compute images list --project paloaltonetworksgcp-public --no-standard-images --filter='name~vmseries-flex-$LICENSE_TYPE'"
  printf '  image %s (license_type=%s)\n' "$IMAGE" "$LICENSE_TYPE"
fi

###############################################################################
bold "==> Checking the regional vCPU quota"
###############################################################################
MACHINE_TYPE=$(tfvar machine_type n2-standard-16)
WORKLOAD_TYPE=$(tfvar workload_machine_type e2-small)
WANT_WORKLOADS=$(tfvar deploy_test_workloads true)
WANT_BRANCH=$(tfvar deploy_branch true)
BRANCH_TYPE=$(tfvar branch_machine_type "$MACHINE_TYPE")
ZONE=$(python3 - <<'PY'
import re
z = "us-central1-a"
try:
    m = re.search(r'^\s*zones\s*=\s*\[\s*"([^"]+)"', open("terraform.tfvars").read(), re.M)
    if m: z = m.group(1)
except FileNotFoundError:
    pass
print(z)
PY
)

vcpus_of() {
  gcloud compute machine-types describe "$1" --zone "$ZONE" --project "$PROJECT" \
    --format='value(guestCpus)' 2>/dev/null || echo ""
}
FW_VCPU=$(vcpus_of "$MACHINE_TYPE")
WL_VCPU=$(vcpus_of "$WORKLOAD_TYPE")

if [[ -z "$FW_VCPU" ]]; then
  yellow "  Could not read vCPU counts (machine type $MACHINE_TYPE in $ZONE?); skipping the quota check."
else
  NEED=$(( FW_VCPU * 2 ))
  WORKLOADS=2
  NEED_DESC="2 x $MACHINE_TYPE"
  if [[ "$WANT_BRANCH" == "true" ]]; then
    BR_VCPU=$(vcpus_of "$BRANCH_TYPE")
    [[ -n "$BR_VCPU" ]] && NEED=$(( NEED + BR_VCPU ))
    WORKLOADS=3
    NEED_DESC="$NEED_DESC + branch $BRANCH_TYPE"
  fi
  if [[ "$WANT_WORKLOADS" == "true" && -n "$WL_VCPU" ]]; then
    NEED=$(( NEED + WL_VCPU * WORKLOADS ))
    NEED_DESC="$NEED_DESC + $WORKLOADS x $WORKLOAD_TYPE"
  fi

  # Regional CPUS, plus the family quota (N2_CPUS for n2-*, ...) where one exists.
  FAMILY=$(echo "${MACHINE_TYPE%%-*}" | tr '[:lower:]' '[:upper:]')_CPUS
  QUOTAS=$(gcloud compute regions describe "$REGION" --project "$PROJECT" --format=json 2>/dev/null \
    | python3 -c '
import json, sys
fam = sys.argv[1]
q = {x["metric"]: x for x in json.load(sys.stdin)["quotas"]}
for m in ("CPUS", fam):
    if m in q:
        print(m, int(q[m]["limit"]), int(q[m]["usage"]))
' "$FAMILY" || true)

  # This stack's own running VMs already count as usage on a re-run.
  OWN=$(gcloud compute instances list --project "$PROJECT" \
    --filter="labels.project=$NAME_PREFIX AND status=RUNNING" \
    --format='value(machineType.basename())' 2>/dev/null \
    | while read -r t; do vcpus_of "$t"; done | awk '{s+=$1} END {print s+0}')

  if [[ -z "$QUOTAS" ]]; then
    yellow "  Could not read the regional quotas. This deployment needs $NEED vCPUs."
  else
    LOW=0
    while read -r METRIC LIMIT USAGE; do
      AVAIL=$(( LIMIT - USAGE + OWN ))
      printf '  %-9s need %s (%s), available %s of %s\n' "$METRIC" "$NEED" "$NEED_DESC" "$AVAIL" "$LIMIT"
      if (( NEED > AVAIL )); then LOW=1; fi
    done <<< "$QUOTAS"
    if [[ $LOW -eq 1 ]]; then
      red "  QUOTA TOO LOW. The apply would fail partway through."
      red "  Request an increase in the console: IAM & Admin > Quotas, filter on"
      red "  'CPUs' / '$FAMILY' for region $REGION."
      [[ "$WANT_BRANCH" == "true" ]] && red "  Setting deploy_branch = false saves the branch firewall's ${BR_VCPU:-?} vCPUs."
      die "Insufficient vCPU quota."
    fi
    green "  vCPU quota is sufficient"
  fi
fi

###############################################################################
bold "==> Checking terraform.tfvars"
###############################################################################
printf '  using %s\n' "$TFVARS"

# A BYOL firewall without an auth code boots but never licenses, which only
# shows up much later as a firewall that passes no traffic.
if [[ $LICENSE_TYPE == byol ]]; then
  AUTH_CODE=$(sed -nE 's/^[[:space:]]*panos_auth_codes[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' "$TFVARS" | tail -1)
  [[ -n $AUTH_CODE && $AUTH_CODE != YOUR-AUTH-CODE ]] \
    || die "license_type is byol but panos_auth_codes is not set in $TFVARS -- add your auth code and re-run"
  if [[ $WANT_BRANCH == true ]] && ! grep -qE '^[[:space:]]*branch_auth_codes[[:space:]]*=[[:space:]]*"[^"]+"' "$TFVARS"; then
    yellow "  NOTE: no branch_auth_codes set; the branch firewall reuses panos_auth_codes,"
    yellow "        so that code must cover THREE instances (the pair plus the branch)."
  fi
fi

# Say it out loud. An open management plane is a legitimate choice for a
# short-lived lab, but it should never be something you discover later.
if grep -qE '^[^#]*mgmt_allowed_cidrs.*0\.0\.0\.0/0' "$TFVARS"; then
  yellow "  WARNING: mgmt_allowed_cidrs is 0.0.0.0/0 -- the firewall web UI and"
  yellow "           XML API are reachable from the entire internet, and PAN-OS"
  yellow "           will be built with no permitted-ip restriction at all."
  yellow "           Fine for a short-lived lab. Narrow it before anything else."
fi

###############################################################################
bold "==> terraform init"
###############################################################################
terraform init -input=false -upgrade

bold "==> terraform validate"
terraform validate

###############################################################################
bold "==> terraform plan"
###############################################################################
terraform plan -input=false -var-file="$TFVARS" -out=tfplan

if [[ $PLAN_ONLY -eq 1 ]]; then
  green "Plan written to ./tfplan. Apply with: terraform apply tfplan"
  exit 0
fi

if [[ $AUTO_APPROVE -eq 0 ]]; then
  echo
  yellow "About to create a VM-Series HA pair in $REGION of project $PROJECT."
  if [[ "$WANT_BRANCH" == "true" ]]; then
    yellow "Plus a branch site with a third firewall ($BRANCH_TYPE) and an IPsec tunnel."
    yellow "Three firewalls plus load balancers and public IPs; this costs real money per hour."
  else
    yellow "Two $MACHINE_TYPE firewalls plus load balancers and public IPs; this costs real money per hour."
  fi
  read -r -p "Type 'yes' to continue: " REPLY
  [[ "$REPLY" == "yes" ]] || { echo "Aborted."; exit 1; }
fi

###############################################################################
bold "==> terraform apply"
###############################################################################
terraform apply -input=false tfplan
rm -f tfplan

###############################################################################
bold "==> Post-deploy configuration and verification"
###############################################################################
yellow "VM-Series takes 10-20 minutes to boot and apply its bootstrap config."
yellow "configure.py polls the management API until it answers."
echo

# -u: stream progress even when the output is redirected to a file.
python3 -u scripts/configure.py || {
  red "Post-deploy configuration reported problems - see above."
  red "Infrastructure is up. Finish configuration with 'python3 scripts/configure.py'"
  red "(safe to re-run); './deploy.sh --verify' only checks, it changes nothing."
  exit 1
}

echo
green "============================================================"
green " Deployment complete."
green "============================================================"
terraform output
echo
bold "Credentials"
printf '  username : %s\n' "$(terraform output -raw admin_username)"
printf '  password : %s\n' "$(cat .secrets/admin_password)"
printf '  ssh key  : %s\n' "$(terraform output -raw ssh_private_key_file)"
echo
bold "Next steps"
cat <<'EOT'
  Open the test web page (shows the private IP of the server that answered):
    http://<floating_service_ip>/

  Test the data path from a workload (over IAP; no public IP needed):
    gcloud compute ssh panw-ha-workload-a --zone us-central1-a --tunnel-through-iap \
      --project "$(terraform output -raw project_id)"
    curl -s https://api.ipify.org     # should show the floating IP

  Test failover (run it again to fail back):
    python3 scripts/configure.py --failover-test

  Branch site (if deployed): from a pair workload, reach the branch over IPsec:
    curl -s http://<branch_workload_private_ip>/ip
  The tunnel is quantum-safe (DH20 + ML-KEM-768/1024 + post-quantum PPK).
  Keys: .secrets/ipsec_psk (authentication), .secrets/ipsec_ppk (RFC 8784 PPK).

  After changing policy on the active firewall, copy it to the passive one:
    python3 scripts/configure.py --sync-config

  Step-by-step guide and troubleshooting: DEPLOYMENT-GUIDE.md

  Tear everything down:
    ./destroy.sh
EOT
