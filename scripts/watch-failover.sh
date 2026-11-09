#!/usr/bin/env bash
#
# Watch the two load balancers' backend health and print a timestamped line
# every time it changes.
#
# Run this in a SECOND terminal window while you suspend the active firewall.
# You will see, live, the moment the load balancers stop sending traffic to
# one firewall and start sending it to the other -- which is the thing a
# failover test is actually proving:
#
#   untrust  external NLB, the floating IP (inbound, egress, IPsec)
#   trust    internal NLB, the workloads' default route
#
#   ./scripts/watch-failover.sh
#
# Press Ctrl-C to stop. This script only reads; it changes nothing.
#
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

bold()  { printf '\033[1m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
dim()   { printf '\033[2m%s\033[0m\n' "$*"; }
die()   { printf '\033[31merror: %s\033[0m\n' "$*" >&2; exit 1; }

command -v terraform >/dev/null || die "terraform not found on PATH"
command -v gcloud    >/dev/null || die "gcloud not found on PATH"
command -v python3   >/dev/null || die "python3 not found on PATH"

# terraform exits 0 with empty output when the state has no outputs yet, so
# every read below is checked for emptiness rather than for exit status.
NO_STATE="no Terraform outputs found in $(pwd) -- run ./deploy.sh first, or wait for it to finish applying"

PROJECT=$(terraform output -raw project_id 2>/dev/null || true)
[ -n "$PROJECT" ] || die "$NO_STATE"
REGION=$(terraform output -raw region 2>/dev/null || true)
[ -n "$REGION" ] || die "$NO_STATE"

# "role service" per line. bash 3.2 on macOS has no associative arrays.
SERVICES=$(terraform output -json backend_services 2>/dev/null \
           | python3 -c 'import json,sys; [print(k, v) for k, v in sorted(json.load(sys.stdin).items())]' 2>/dev/null || true)
[ -n "$SERVICES" ] || die "$NO_STATE"

snapshot() {
  local role service
  while read -r role service; do
    gcloud compute backend-services get-health "$service" --region "$REGION" \
      --project "$PROJECT" --format=json 2>/dev/null \
      | python3 -c '
import json, sys
role = sys.argv[1]
for b in json.load(sys.stdin) or []:
    for h in b.get("status", {}).get("healthStatus", []):
        print("%-8s %-24s %s" % (role, h["instance"].rsplit("/", 1)[-1], h.get("healthState", "UNKNOWN")))
' "$role"
  done <<< "$SERVICES" | sort
}

bold "Watching load-balancer backend health in $PROJECT / $REGION"
while read -r role service; do dim "  $role: $service"; done <<< "$SERVICES"
echo
dim "Polling every 2s. Ctrl-C to stop. Nothing is modified."
echo

PREV=""
PREV_AT=0

while true; do
  CUR=$(snapshot || true)

  if [ -z "$CUR" ]; then
    printf '\033[33m[%s] no backend health returned (transient API error?)\033[0m\n' "$(date '+%H:%M:%S')"
    sleep 2
    continue
  fi

  if [ "$CUR" != "$PREV" ]; then
    NOW=$(date +%s)
    TS=$(date '+%H:%M:%S')
    if [ -z "$PREV" ]; then
      bold "[$TS] baseline -- backend health:"
    else
      green "[$TS] *** HEALTH CHANGED *** ($((NOW - PREV_AT))s since the last change)"
    fi
    while IFS= read -r r; do
      [ -z "$r" ] && continue
      printf '           %s\n' "$r"
    done <<< "$CUR"
    echo
    PREV="$CUR"
    PREV_AT=$NOW
  fi

  sleep 2
done
