# Palo Alto Networks VM-Series in Google Cloud: HA Pair plus an IPsec-Connected Branch Site

> [!WARNING]
> **Not for production use.** This project is a demonstration. It was built
> to show two things: an active/passive firewall pair spread across two
> Google Cloud zones can fail over while keeping a floating public IP
> address, and a branch site's IPsec tunnel to that address follows the
> failover.
>
> **Use it at your own risk.** It is not officially supported by Palo Alto
> Networks, Google, or any other entity. No warranty is given, and nobody is
> responsible for any cost, outage, security exposure, or other consequence
> of using it.

Terraform and Python that build **three Palo Alto Networks VM-Series
firewalls** in a Google Cloud project of your choice (region `us-central1` by default):

1. **A security site with an active/passive high-availability (HA) pair**,
   one firewall in each of two zones. Test servers sit behind the pair in two
   spoke VPC networks, and a test web site is published on a **floating
   public IP** that always reaches whichever firewall is active.
2. **A branch site with a standalone firewall**, licensed at first boot from
   its own bootstrap package, with a test server behind it.
3. **A quantum-safe IPsec tunnel** from the branch firewall to the pair's
   floating IP, joining the two sites. Because the pair's end of the tunnel
   is the floating IP, the tunnel follows the active firewall through a
   failover. Its keys combine classical ECDH with two NIST ML-KEM key
   exchanges and a post-quantum pre-shared key, so traffic recorded today
   cannot be decrypted by a future quantum computer (design note 15).

All three firewalls run PAN-OS 12.2.3 (the first release with every
post-quantum option the tunnel uses), and each is updated to the latest
Applications and Threats, Antivirus and WildFire content, with recurring
updates scheduled.

One command (`./deploy.sh`) builds, configures and verifies all three. The
branch site and tunnel are on by default. Set `deploy_branch = false` to
build only the HA pair.

**If you have never used this project, start with
[`DEPLOYMENT-GUIDE.md`](DEPLOYMENT-GUIDE.md).** It assumes no Terraform,
Google Cloud, or Palo Alto experience and shows the expected output at every
step. This README is the reference: what gets built, how failover and the
tunnel work, and why it is designed the way it is.

---

## Architecture at a glance

```
                                       Internet
               ┌──────────────────────────┴──────────────────────────┐
     branch untrust public IP                               floating IP (external NLB)
               │                                     (always reaches the ACTIVE firewall)
               │◄═════════ IPsec tunnel (IKEv2, NAT-T, PQC) ════════►│
               │                                                     │
 ┌─────────────┴─────────────┐   ┌───────────────────────────────────┴───────────────┐
 │ BRANCH SITE 10.200.0.0/16 │   │ SECURITY SITE 10.100.0.0/16                       │
 │ us-central1-a             │   │                                                   │
 │                           │   │   us-central1-a                   us-central1-b   │
 │  Branch FW (standalone)   │   │   FW-A  ACTIVE  ◄── HA1 + HA2 ──► FW-B  PASSIVE   │
 │             │             │   │        │                                          │
 │             │             │   │        │  internal NLB = workloads' next hop      │
 │  test server + web page   │   │   spoke A test server          spoke B test server│
 │  10.200.10.0/24           │   │   10.100.20.0/24               10.100.21.0/24     │
 └───────────────────────────┘   └───────────────────────────────────────────────────┘
```

| Part | What it is | What it demonstrates |
|---|---|---|
| **Security site (HA pair)** | FW-A and FW-B, active/passive across two zones, behind an external and an internal passthrough Network Load Balancer, with a test server in each of two spoke VPCs | Failover with a public IP that does not change: both load balancers stop sending to the failed firewall and start sending to the new active one, with no API calls |
| **Branch site** | One standalone VM-Series and one test server | A third firewall, licensed at first boot from its own bootstrap package |
| **IPsec tunnel** | Route-based, quantum-safe IKEv2 tunnel from the branch firewall to the floating IP | Site-to-site traffic between the two sites. The tunnel stays pointed at the floating IP when the pair fails over |

### What happens on failover

Only one firewall of the pair handles traffic at a time. Both firewalls are
backends of two load balancers:

- an **external passthrough NLB** whose static IP is the **floating IP**
  (inbound, egress and the IPsec tunnel), and
- an **internal passthrough NLB** that is the **next hop of the default
  route** the workloads use.

Each load balancer's health check probes the firewall itself, and only the
**active** firewall's dataplane answers. If the active firewall fails, the
passive one takes over, starts answering the health checks, and both load
balancers move to it. In two failover tests on the deployed stack both load
balancers had moved about **10 seconds** after the active firewall was
suspended, and the published web site answered again through the new active
firewall within **20 to 35 seconds**.

The branch firewall's tunnel peer is the floating IP, not either firewall's
own address, so nothing changes at the branch. Both nodes of the pair carry
the floating IP on a loopback interface, so the IPsec security associations
(SAs) the new active firewall inherits over HA2 are addressed correctly. In
the two tests the tunnel carried traffic through the new active firewall
within **0 to 17 seconds** of the web site recovering. If the inherited
SAs ever fail to carry traffic, the tunnel monitors on both ends renegotiate
(design note 14). `configure.py --failover-test` checks the tunnel again
after each failover.

---

## Quick start

```bash
gcloud auth login                         # the gcloud CLI
gcloud auth application-default login     # credentials Terraform uses
cp terraform.tfvars.example terraform.tfvars
open -e terraform.tfvars                  # set the required values below
./deploy.sh                               # check, plan, confirm, build, configure, verify
```

### Required values: your project ID and license code

This repository contains no project IDs, license codes or other
deployment-specific values. The **project ID** comes from an environment
variable, so no file in this directory holds it; add it to your shell
profile (`~/.zshrc`) and open a new terminal:

```bash
export TF_VAR_project_id="your-project-id"
```

Terraform reads `TF_VAR_project_id` as the `project_id` variable. Don't also
set `project_id` in `terraform.tfvars`: Terraform lets the file override the
environment, so `deploy.sh` refuses to run if the two disagree.

Everything else goes in `terraform.tfvars`, which is **git-ignored**, so it
never leaves your machine. Never put these values in any committed file.

| Variable | Required | What to put there |
|---|---|---|
| `TF_VAR_project_id` (environment) | **yes** | Your Google Cloud project ID, exported in your shell rather than written to a file |
| `panos_auth_codes` | **yes**, for `license_type = "byol"` | Your VM-Series auth code from the Palo Alto Networks support portal. It must cover three firewalls, or set `branch_auth_codes` (see [Licensing](#licensing)) |
| `branch_auth_codes` | no | A separate auth code for the branch firewall |
| `mgmt_allowed_cidrs` | recommended | Who may reach the firewalls' management pages (see [Operating notes](#operating-notes)) |

If you skip the copy step, `./deploy.sh` writes a starter
`terraform.tfvars` on its first run and stops so you can fill it in. It
refuses to continue while `TF_VAR_project_id` is unset or `panos_auth_codes`
still holds its placeholder. Every other setting is optional and listed, with its
default, in `terraform.tfvars.example`. The PAN-OS admin password, SSH key,
IPsec pre-shared key and post-quantum pre-shared key are generated for you
into `.secrets/`, which is also git-ignored.

Allow about **35 minutes**: roughly 5 for Terraform, then 10 to 20 while the
firewalls boot, then several minutes of configuration and content
downloads. When it finishes:

```bash
terraform output floating_service_ip           # open http://<this IP>/ in a browser
python3 scripts/configure.py --failover-test   # suspend the active firewall, measure recovery, re-check the tunnel
```

The web page shows the private IP of the server that answered. It should
show the same server before and after a failover.

| Command | What it does |
|---|---|
| `./deploy.sh` | Pre-flight checks, plan, prompt, apply, then `configure.py` |
| `./deploy.sh --plan-only` | Pre-flight checks and plan; builds nothing |
| `./deploy.sh --yes` | Same as `./deploy.sh` without the prompt |
| `./deploy.sh --verify` | Same as `configure.py --verify-only` |
| `python3 scripts/configure.py` | Post-deploy configuration of all three firewalls, then verification (safe to re-run) |
| `python3 scripts/configure.py --verify-only` | Health check of the pair, the load balancers, the published web site and the tunnel; changes no configuration |
| `python3 scripts/configure.py --failover-test` | Suspend the active firewall, time the load balancers' switch and the web site's recovery, restore it as standby, then re-check the tunnel |
| `python3 scripts/configure.py --sync-config` | Copy policy changes from the active firewall to the passive one |
| `./scripts/watch-failover.sh` | Read-only live view of both load balancers' backend health (run in a second terminal) |
| `./destroy.sh` | Delete everything |

---

## What gets built

### Security site: the HA pair

Google Cloud places every network interface (NIC) of a VM in a **different
VPC network**, so the pair uses four: untrust, mgmt, trust and ha2. Subnets
are regional, so both firewalls share one subnet per role even though they
run in different zones.

```
                                Internet
                                   │
                  floating IP (external passthrough NLB)
                     delivers only to the ACTIVE firewall
                                   │
          us-central1-a            │            us-central1-b
   ┌──────────────────────────┐    │    ┌──────────────────────────┐
   │ FW-A   (active)          │    │    │ FW-B   (passive)         │
   │ untrust  10.100.2.10  ◄──┼─ NLB ──►│ untrust  10.100.2.11     │  nic0
   │ mgmt     10.100.0.10  ◄──┼─ HA1 ──►│ mgmt     10.100.0.11     │  nic1
   │ trust    10.100.3.10  ◄──┼─ ILB ──►│ trust    10.100.3.11     │  nic2
   │ ha2      10.100.1.10  ◄──┼─ HA2 ──►│ ha2      10.100.1.11     │  nic3
   │ tunnel.1 169.254.100.1   │         │ tunnel.1 169.254.100.1   │
   └────────────┬─────────────┘         └──────────────────────────┘
                │ trust VPC: 0.0.0.0/0 -> internal NLB 10.100.3.100,
                │ exported to both spokes over VPC peering
   ┌────────────┴─────────────┐         ┌──────────────────────────┐
   │ spoke A 10.100.20.0/24   │         │ spoke B 10.100.21.0/24   │
   │ test server + web page   │         │ test server + web page   │
   └──────────────────────────┘         └──────────────────────────┘
```

On failover nothing is rewritten: FW-B starts passing the health checks, FW-A
stops, and both load balancers follow. Both firewalls carry the same tunnel
interface address and the same loopback addresses; only the active one has
its dataplane up.

| Layer | What |
|---|---|
| Network | 4 VPC networks for the firewall NICs (untrust, mgmt, trust, ha2), each with one regional subnet carved from `10.100.0.0/16`, plus 2 workload spoke VPCs peered to trust |
| Firewalls | 2 × VM-Series on `n2-standard-16` (16 vCPU / 64 GB, needed for the licensed model), 4 NICs each, IP forwarding on |
| Load balancers | External passthrough NLB (floating IP, all protocols and ports) and internal passthrough NLB (`10.100.3.100`, next hop for `0.0.0.0/0`), both with TCP 443 health checks against the firewalls |
| Public IPs | 1 static external IP per firewall for management, plus **1 floating IP** (the external NLB) that serves inbound traffic, outbound traffic and the tunnel |
| Service account | Firewall service account: read its own bootstrap buckets, plus the read-only project roles Palo Alto Networks' Google Cloud modules give VM-Series (design note 10). No permission to change routes or addresses: failover does not need any |
| Test workloads | 1 × Debian 12 `e2-small` per spoke, managed over Identity-Aware Proxy (IAP) TCP forwarding with OS Login. No public IP. Each runs a small web server showing its own IP |

| Google Cloud NIC | PAN-OS interface | Role | Address |
|---|---|---|---|
| nic0 | `ethernet1/1` | untrust (internet side, external NLB backend) | DHCP (reserved NIC IP) |
| nic1 | `management` | Web UI, XML API, and the HA1 control link | DHCP (reserved NIC IP) |
| nic2 | `ethernet1/2` | trust (inside, internal NLB backend) | DHCP (reserved NIC IP) |
| nic3 | `ethernet1/3` | HA2 session-state sync (UDP 29281) | static |
| — | `loopback.1` | Floating IP: health checks, IKE local address, egress SNAT | floating IP /32 |
| — | `loopback.2` | Internal NLB address: health checks | `10.100.3.100/32` |
| — | `tunnel.1` | IPsec to the branch, zone `vpn` | `169.254.100.1/30` |

The external passthrough NLB delivers only to a VM's nic0, so the pair runs
with the VM-Series **management-interface swap**: nic0 is `ethernet1/1` and
nic1 is management.

### Branch site: the standalone firewall

```
                         Internet
                            │
         branch untrust public IP  ◄═══ IPsec ═══►  floating IP (security site)
                            │
                            │  us-central1-a
   ┌────────────────────────┴─────┐
   │ Branch FW (standalone)       │
   │ mgmt     10.200.0.10  (IP)   │  nic0
   │ untrust  10.200.1.10  (IP)   │  nic1
   │ trust    10.200.2.10         │  nic2
   │ tunnel.1 169.254.100.2       │
   └──────────────┬───────────────┘
                  │ branch trust VPC: 0.0.0.0/0 -> 10.200.2.10 (workload tag only)
   ┌──────────────┴───────────────┐
   │ workload 10.200.10.0/24      │
   │ test server + web page       │
   └──────────────────────────────┘
```

| Layer | What |
|---|---|
| Network | 3 VPC networks (mgmt, untrust, trust) with subnets from `10.200.0.0/16` (`branch_vpc_cidr`); the workload subnet is in the trust network |
| Firewall | 1 × VM-Series, same image as the pair, `n2-standard-16` by default (`branch_machine_type`, empty = `machine_type`), 3 NICs, no HA, no interface swap |
| Public IPs | 1 static external IP for management, 1 on untrust as the tunnel endpoint |
| Service account | Its own: of the bootstrap buckets, **only** its own; the same read-only project roles as the pair |
| Untrust VPC firewall rule | Admits only the floating IP. Nothing is published at the branch |
| Test workload | 1 × `e2-small`, same web server as the pair's test servers, IAP-managed |

| Google Cloud NIC | PAN-OS interface | Role | Address |
|---|---|---|---|
| nic0 | `management` | Web UI, XML API, licensing, content updates | DHCP (reserved NIC IP) |
| nic1 | `ethernet1/1` | untrust (internet side, tunnel endpoint) | DHCP (reserved NIC IP) |
| nic2 | `ethernet1/2` | trust (inside) | DHCP (reserved NIC IP) |
| — | `tunnel.1` | IPsec to the HA pair, zone `vpn` | `169.254.100.2/30` |

### Shared by both sites

| Layer | What |
|---|---|
| Bootstrap | One Cloud Storage bucket per firewall (uniform access, public access prevented, versioned), holding its `init-cfg.txt`, `bootstrap.xml` and license auth code |
| Credentials | One PAN-OS admin password and one SSH key for all three firewalls |
| Local files | `.secrets/admin_password` (PAN-OS password), `.secrets/panw-ha-key.pem` (SSH key) `.secrets/ipsec_psk` (IKE pre-shared key) and `.secrets/ipsec_ppk` (post-quantum pre-shared key), mode 0600, git-ignored |

### The IPsec tunnel

| Item | Setting |
|---|---|
| Endpoints | Branch untrust public IP ↔ the pair's floating IP |
| IKE | IKEv2 only, AES-256-GCM, DH group 20 (ECDH P-384) **plus** additional key exchanges ML-KEM-768 (round 1) and ML-KEM-1024 (round 2), 8 h; profile `panw-ike-pqc`. Authentication: pre-shared key (generated into `.secrets/ipsec_psk`, or set `ipsec_psk`) |
| Post-quantum pre-shared key | RFC 8784 PPK `ppk-1`, negotiation mode **mandatory**, 256-bit (generated into `.secrets/ipsec_ppk`, or set `ipsec_ppk`). Never sent on the wire |
| Gateway options | IKEv2 fragmentation on (the ML-KEM messages exceed one packet), PQ KEM on, block vulnerable cipher on |
| IPsec | ESP AES-256-GCM, PFS DH group 20 **plus** ML-KEM-768, 1 h; profile `panw-ipsec-pqc` |
| NAT traversal | On at both ends. The branch sits behind Google Cloud's 1:1 NAT and identifies itself by its **public** IP; the pair owns the floating IP directly (IKE ID type `ipaddr` on both) |
| Tunnel interfaces | `tunnel.1` on all three firewalls, `169.254.100.0/30` (`tunnel_cidr`): `.1` on the pair, `.2` at the branch |
| Routing | Static route on each end: the other site's CIDR via `tunnel.1`. The pair's workloads need no change (their default route already reaches the active firewall) |
| Tunnel monitoring | Both ends ping the other's tunnel address every 3 s (profile `panw-tunnel-monitor`, 5 misses = down, action wait-recover). Keeps an SA up at all times and renegotiates after a failover if needed (design note 14) |
| Names | Pair: IKE gateway `branch-gw`, tunnel `to-branch`. Branch: IKE gateway `hub-gw`, tunnel `to-hub` |

### Firewall policy

| Rule | On | Source of truth | What it does |
|---|---|---|---|
| `outbound-snat` (NAT) | all three | bootstrap | Workload egress is source-NATed. On the pair to the floating IP; at the branch to the untrust interface (Google Cloud maps it to the branch public IP) |
| `allow-health-checks` | pair | bootstrap | Google Cloud health-check ranges → the floating and internal NLB addresses, TCP 443 |
| `allow-outbound` | all three | bootstrap | trust → untrust |
| `allow-east-west` | pair | bootstrap | Traffic between the two workload spokes, inspected on trust |
| `inbound-dnat` (NAT) | pair | `configure.py` | Floating IP, TCP 80 → the test web server. Also source-NATs to the active firewall's trust address (see design notes) |
| `allow-inbound` | pair | `configure.py` | untrust → trust for the published service |
| `allow-site-to-site` | all three | `configure.py` | trust ↔ vpn, between the two sites' CIDRs |
| `allow-tunnel-monitor` | all three | `configure.py` | Ping between the tunnel interface addresses (vpn → vpn) |
| `allow-ike` | all three | `configure.py` | IKE and ESP between the tunnel peer's public IP and this firewall's own IKE source, both directions (untrust → untrust; see design note 13) |
| `deny-all` | all three | bootstrap | Logged clean-up rule. Every rule above sits before it |

The inbound rules are added by `configure.py` rather than the bootstrap
because their target is a workload IP, and the workloads are built after the
firewalls boot. Set `enable_inbound_dnat = false` to skip them, or
`inbound_target_ip` / `inbound_service` to publish something else. Why the
tunnel rules also come from `configure.py` is design note 11.

---

## How it is configured

**Terraform** builds the VPC networks, load balancers and all three
firewalls. Each firewall boots from its own bootstrap package, which sets
interfaces, loopbacks, zones, virtual routers, the egress and health-check
policy, the admin accounts and (for BYOL) the license. The pair's package
also carries the HA settings.

**`scripts/configure.py`** then does what a bootstrap package cannot. Run
with no arguments, it is idempotent: re-running changes nothing that is
already right.

1. Waits for all three firewalls' management APIs and logs in.
2. Reports licenses and fetches them if missing.
3. **Content updates, on all three firewalls:** downloads and installs the
   newest Applications and Threats package (it carries the Advanced Threat
   Prevention signatures), then the newest Antivirus and WildFire packages if
   those licenses are present. Then it schedules recurring updates: threats
   every 30 minutes, antivirus hourly, WildFire every minute, all
   download-and-install. Each node of the pair is updated on its own, because
   HA config sync is off.
4. **IPsec tunnel:** configures both ends (crypto profiles, `tunnel.1`, IKE
   gateway, IPsec tunnel, static route, zone `vpn`, the tunnel rules) on all
   three firewalls, and commits each.
5. Creates or updates the inbound web rules on the active firewall, commits,
   and syncs policy to the passive firewall.
6. Verifies: HA state, each firewall's next hops, that **both load balancers
   see exactly the active firewall as healthy**, that `http://<floating-ip>/`
   answers, and the tunnel. For the tunnel it checks for an SA at the branch
   (and starts negotiation if there is none), reports the SA on the active
   firewall of the pair, **fails unless both ends' live SAs show the PPK and
   the ML-KEM exchanges** (so a fallback to classical crypto cannot pass
   unnoticed), then has the branch test server fetch
   `http://<pair test server>/ip` over IAP SSH, across the tunnel.

`--verify-only` runs steps 1, 2 and 6 only.

---

## Design decisions

Notes 1 to 14 were first verified on a live deployment of PAN-OS 11.2.15, and
note 15 on PAN-OS 12.2.3, in Google
Cloud (`us-central1`), including load-balancer failover, loopback health
checks, IKE from the floating IP, inbound publishing, the tunnel end to end,
and a failover test. Several record problems found on that first deploy, so
they are worth knowing before you change anything.

### HA pair

**1. Load balancers move the traffic; nothing calls an API.**
Both firewalls are backends of an external passthrough NLB (the floating IP)
and an internal passthrough NLB (the workloads' next hop). Each health check
opens TCP 443 to the load balancer's own address, which each firewall carries
on a loopback (`loopback.1`, `loopback.2`) with the `lb-health` interface
management profile, restricted to Google's health-check ranges. A passive
PAN-OS node's dataplane does not answer, so the load balancers only ever
send to the active node. The firewalls' service account therefore needs no
permission to change routes or addresses, and there are no route tables to
rewrite or addresses to move. Both backend services use
`NEVER_PERSIST` connection tracking, so flows leave a node the moment it
turns unhealthy.

Two details found on the first deploy:

- The internal NLB's forwarding rule is `TCP`, not `L3_DEFAULT` (all
  protocols). Google Cloud refuses an `L3_DEFAULT` internal forwarding rule
  as a route's next hop. As a next hop the internal NLB forwards every
  protocol anyway, so ICMP, UDP and the rest still reach the firewall.
- Each firewall's instance-group membership is its own Terraform resource,
  rebuilt with the firewall. With the instance listed inside the group,
  `terraform apply -replace` on a firewall left both groups empty and both
  load balancers with no backends.
- Connection draining is 10 seconds instead of Google Cloud's 300-second
  default. Draining applies only when a firewall is removed from its group
  (a rebuild or teardown), never to health-check failover; at the default,
  every teardown waited five minutes per firewall.

**2. Passthrough means no translation, so the floating IP lives on the firewall.**
Passthrough load balancers deliver packets with their original destination.
Inbound traffic therefore reaches the firewall addressed to the floating IP,
which is why the inbound NAT rule, the IKE gateway, and the egress SNAT all
use the floating IP itself (`loopback.1`, zone untrust). The same address is
configured on both nodes; only the active node's dataplane uses it.

**3. Two virtual routers, because the health checks share a source range.**
Both load balancers' health checks come from `35.191.0.0/16`. Replies to the
internal NLB's probes must leave on trust and replies to the external NLB's
probes on untrust, and one routing table cannot do both. So `loopback.2` and
`ethernet1/2` sit in virtual router `trust` (with routes for the
internal-NLB health-check ranges via the trust gateway), while `loopback.1`,
`ethernet1/1` and `tunnel.1` sit in `default`. Each router hands the other's
traffic over with a `next-vr` route.

**4. Management-interface swap.**
The external passthrough NLB delivers only to nic0, so on the pair nic0 is
`ethernet1/1` (untrust) and nic1 is management (`mgmt-interface-swap` in
`init-cfg.txt` and in the instance metadata). The branch has no load
balancer and keeps the usual order.

**5. Preemption is off.**
A returning firewall that grabs the active role back while the load
balancers are still settling on its peer makes traffic flap between the two.
A restored firewall comes back as **standby**, and failback is deliberate:
run `--failover-test` again, or suspend the active firewall.

**6. HA configuration sync is off; use `configure.py --sync-config` instead.**
`configure.py` manages each node's network configuration (the tunnel, its
route, the monitor profile) on its own, so native config sync would only
duplicate it. Instead, `--sync-config` copies `shared` and `vsys1` (rules,
NAT, objects, zones, profiles) from the active firewall to the passive one
and commits there. It never copies network, HA, management or admin
settings. `configure.py` also checks that each firewall's next hops are on
its own subnets ("Firewall next hops").

**7. Inbound traffic is source-NATed at the firewall.**
The inbound rule translates the client's source address to the active
firewall's trust address, which guarantees the reply returns through the same
firewall and lets the workload spokes admit only the security site's range.
The trade-off: the web server sees the firewall, not the real client, as the
source.

**8. Hub and spoke, so east-west traffic is inspected.**
In Google Cloud, subnets in the same VPC network route to each other
directly, and a firewall cannot be inserted between them. Each workload
therefore has its own spoke VPC, peered to the trust VPC. The trust VPC's
default route (next hop: the internal NLB) is exported to both spokes. VPC
peering is not transitive, so spoke A has no route to spoke B except that
default route, and spoke-to-spoke traffic crosses the active firewall
(`allow-east-west`). The spokes have no default internet route of their own.

**9. Existing connections may not survive a failover.**
HA2 synchronises sessions, but the active firewall source-NATs inbound
traffic to its own trust address, which differs per node, so those sessions
reset and clients reconnect. New connections work as soon as the load
balancers move.

**10. The firewalls' service account needs the standard VM-Series roles.**
Granted only log and metric write plus read access to its bootstrap bucket,
every firewall came up on factory configuration: bootstrap never completed,
with or without a license, and the admin account from `bootstrap.xml` was
never created. With the project roles Palo Alto Networks' own Google Cloud
Terraform modules give VM-Series (`viewer`, `compute.networkViewer`,
`monitoring.viewer`, `stackdriver.accounts.viewer`,
`stackdriver.resourceMetadata.writer`, log and metric write), all three
bootstrapped and licensed in about 7 minutes. Every one of those roles is
read-only or write-to-logs, so the point of note 1 stands: the firewalls
cannot change routes or addresses. The instances depend on the role
bindings, so they never boot before IAM has them.

### Branch site and tunnel

**11. The tunnel is configured over the XML API, not in the bootstrap.**
When the pre-shared key is sent through the API, PAN-OS stores it encrypted.
Using the API also means a pair that is already running gets the tunnel
without being rebuilt. Each node of the pair gets its own copy of the
tunnel's network configuration, because HA config sync is off (note 6). The
tunnel policy comes out identical on both nodes, so `--sync-config` has
nothing extra to copy.

**12. The pair's end of the tunnel is the floating IP.**
The IKE gateway on each node of the pair uses `loopback.1` (the floating IP)
as its local address and IKE ID. The branch therefore always peers with the
same public address, and a failover needs no change at the branch.

**13. NAT traversal, public IKE IDs, and a two-way IKE rule.**
The branch sits behind Google Cloud's 1:1 NAT: it only knows its private
untrust address, so it identifies itself by its public IP (the default ID
would be the private address, which the pair would not accept). NAT-T is on
at both ends. The same NAT shapes `allow-ike`: a firewall's own IKE packets
are checked against its security policy too. The branch's leave from its
**private** untrust address, the pair's from the floating IP, and the peer's
arrive from its **public** one, so `allow-ike` lists the peer's address and
this firewall's own IKE source as both source and destination.

**14. Both ends monitor the tunnel.**
HA2 copies the active firewall's IPsec SAs to the passive one. Their local
address is the floating IP, which the new active firewall also owns, so they
keep working after a failover: in two tests the tunnel carried traffic
through the new active firewall within 0 to 17 seconds of the data path
recovering, well inside the ~15 s it takes the tunnel monitor to declare
it down. IKE SAs are not copied, though. If the inherited SAs do not carry traffic, the new active firewall's
tunnel monitor fails (about 15 s: 5 pings 3 s apart) and, with no IKE SA to
rekey inside, it negotiates a fresh one, which the branch accepts in place
of its stale one. With only the branch monitoring, a branch can keep
retrying inside a stale IKE SA until dead-peer detection expires it (about
10 minutes). A passive firewall's monitor sits idle, because its dataplane
is down.

**15. The tunnel is quantum-safe, which is why the build needs PAN-OS 12.2.3.**
A classical Diffie-Hellman exchange can be recorded today and broken later
by a quantum computer running Shor's algorithm ("harvest now, decrypt
later"). Every key the tunnel uses therefore depends on three independent
secrets, and an attacker must break all of them: ECDH group 20; two NIST
FIPS 203 ML-KEM exchanges (768, then 1024) carried in IKE_INTERMEDIATE
messages (RFC 9242 / RFC 9370); and a post-quantum pre-shared key mixed into
the key derivation (RFC 8784), which is never transmitted. Child SAs and
every rekey get PFS from group 20 plus ML-KEM-768. PPK negotiation is
mandatory and the gateways block vulnerable ciphers, so the tunnel never
falls back to classical-only keys. AES-256-GCM keeps the symmetric layer
strong against Grover's algorithm. PAN-OS 11.2 offers only the
pre-standard Kyber, ML-KEM arrived in 12.1, and Palo Alto documents
12.2.3 as the minimum for the gateway options used here, so `panos_version`
refuses anything older. Verified on a live PAN-OS 12.2.3 deployment in
Google Cloud: all three firewalls committed the configuration, and
`show vpn ike-sa` reported
`PSK/DH20+PPK/AES256-GCM16/COMBINED/ML-KEM-768/ML-KEM-1024` at both ends,
with IPsec SAs on AES-256-GCM and PFS `DH20` + `ML-KEM-768` (the passive
firewall holds the same SA, copied over HA2).

---

## Operating notes

**Changing policy on the pair.** Make the change on the **active** firewall
(web UI or CLI) and commit it, then run:

```bash
python3 scripts/configure.py --sync-config
```

It refuses to run if the passive firewall has uncommitted changes, warns if
the active one does (only committed config is copied), and skips the commit
when the two already match. Network settings (interfaces, virtual routers,
IPsec) are per-firewall: change those on each firewall individually.

**Changing policy at the branch.** The branch firewall is standalone: change
it directly and commit. Nothing is synced to or from it.

**Changing the bootstrap.** `bootstrap.xml` is read only at a firewall's
first boot. Editing the template and applying updates the files in Cloud
Storage but not a running firewall. To rebuild firewalls with a new
bootstrap:
`terraform apply -replace='google_compute_instance.fw["a"]' -replace='google_compute_instance.fw["b"]'`
for the pair, `-replace='google_compute_instance.branch_fw[0]'` for the
branch. Then run `configure.py` again to restore the tunnel and content
updates.

**Changing the pre-shared key or the post-quantum PPK.** `configure.py` sets
both keys when it creates an IKE gateway, but cannot compare them later
because PAN-OS stores them encrypted. To change one, set `ipsec_psk` or
`ipsec_ppk` (or generate a new PPK with
`terraform apply -replace=random_id.ipsec_ppk`), delete the IKE gateways (`branch-gw`
on both nodes of the pair, `hub-gw` at the branch), and re-run
`configure.py`.

**Terraform after a failover is safe.** Nothing in Terraform's state records
which firewall is active: the load balancers decide that from health checks.
`terraform apply` never undoes a failover.

**Leaving out the branch.** Set `deploy_branch = false`. On an existing
deploy that removes the branch infrastructure; the tunnel configuration stays
on the pair until you delete it.

**Reaching the test workloads.** They have no public IP. Use IAP TCP
forwarding with OS Login:

```bash
gcloud compute ssh panw-ha-workload-a --zone us-central1-a --tunnel-through-iap
```

Your account needs `roles/iap.tunnelResourceAccessor` and an OS Login role
(`roles/compute.osAdminLogin`); project owners have both. IAP reaches the VM
directly, not through the firewalls, so it works even when the data path is
broken.

**Management access.** Two variables control who can reach the management
interfaces of all three firewalls, and both feed the VPC firewall rules and
the firewalls' own PAN-OS `permitted-ip` list:

| Variable | Default | Allows |
|---|---|---|
| `mgmt_allowed_cidrs` | your public IP (`deploy.sh` writes it on first run) | HTTPS and SSH |
| `admin_workstation_cidrs` | `["0.0.0.0/1", "128.0.0.0/1"]` (all of IPv4) | All traffic, rule description "Admin Workstation" |

The wide default exists because corporate egress through Prisma Access uses a
different public IP per destination, so the address a firewall sees cannot be
predicted. Narrow it to `/32`s for anything long-lived. The firewalls' serial
console (`gcloud compute connect-to-serial-port <name> --zone <zone>`) is
enabled as a fallback that needs no network access to the firewall.

**Credentials.** The PAN-OS superuser on all three firewalls is `pandmin`;
its password is in `.secrets/admin_password`. The image's built-in `admin`
account is kept as a **key-only** superuser (`.secrets/panw-ha-key.pem`), so
a bad password can never lock you out.

### Licensing

For BYOL, set your auth code in `terraform.tfvars`. Each firewall redeems a
code from its bootstrap package at first boot.

| Setting | Used by | Must cover |
|---|---|---|
| `panos_auth_codes` | FW-A, FW-B, and the branch if `branch_auth_codes` is empty | 3 instances (2 if you set `branch_auth_codes` or `deploy_branch = false`) |
| `branch_auth_codes` | the branch firewall | 1 instance |

`terraform.tfvars` is git-ignored, so the codes stay out of version control.
`deploy.sh` refuses to run a BYOL deploy without `panos_auth_codes`, warns
when the branch is reusing it, and checks that the VM-Series image
(`vmseries-flex-<license_type>-1223` in `paloaltonetworksgcp-public`)
exists before planning. Replacing a firewall does not release its license:
deactivate old serial numbers in the Palo Alto support portal or the code may
run out of seats. Antivirus and WildFire content updates need the matching
subscriptions on the license; without them `configure.py` installs
Applications and Threats only and says so.

### Cost

| Part | Resources | Roughly |
|---|---|---|
| Security site | 2 × `n2-standard-16`, 2 × `e2-small`, 2 load balancers, 3 static IPs | $1.65 per hour |
| Branch site | 1 × `n2-standard-16`, 1 × `e2-small`, 2 static IPs | $0.80 per hour |
| **Total** | | **about $2.45 per hour (about $59 per day)** |

These are approximate on-demand list prices for `us-central1`; licensing is
extra. The build needs 52 vCPUs of regional CPU and N2 quota (`deploy.sh`
checks). `./destroy.sh` removes everything.

---

## Known trade-offs

- **Failover waits on health checks**: the load balancers moved in about 10
  seconds and the published site answered again in 20 to 35 seconds
  (measured twice), because recovery waits on PAN-OS promoting the passive
  node and on two failed health checks. The tunnel followed within another
  0 to 17 seconds; it would take longer only if the inherited SAs had to be
  renegotiated (design note 14).
- **Half the pair's capacity idles**: the passive firewall passes no traffic.
- **Two firewalls in the pair, no horizontal scaling.**
- **Policy sync is a command, not automatic** (see design note 6). Panorama
  is the fully managed alternative, and would also manage the branch.
- **One branch, one tunnel.** Adding branches means more VPC networks, a
  firewall, an IKE gateway and a tunnel interface per site.

The reasons to choose this model are a single, predictable public IP (as a
fixed IPsec tunnel endpoint, which the branch site demonstrates) and HA2
session-state replication. If neither matters, active/active firewalls
behind the same load balancers (or an autoscaled managed instance group) are
usually the better fit, and most of this network layout would carry over.

---

## Layout

```
README.md                      this file: reference and design notes
DEPLOYMENT-GUIDE.md            step-by-step guide, no prior experience assumed
deploy.sh                      pre-flight checks, plan/apply, then configure.py
destroy.sh                     guarded teardown
versions.tf                    Terraform and provider versions
variables.tf                   all inputs, with validation
main.tf                        locals, image lookup, addressing, credentials
vpc.tf                         security site VPC networks, subnets, spokes, peering, routes
vpc_firewall_rules.tf          security site VPC firewall rules
service_accounts.tf            HA pair and workload service accounts
bootstrap.tf                   Cloud Storage bootstrap buckets and the pair's rendered configs
firewalls.tf                   HA pair addresses and firewall instances
load_balancers.tf              external NLB (floating IP) and internal NLB (next hop)
workloads.tf                   security site test servers
branch.tf                      branch networks, firewall, test server, service account and bootstrap (deploy_branch)
outputs.tf                     outputs, including configure_inputs for configure.py
templates/init-cfg.txt.tftpl          PAN-OS bootstrap parameters (all three firewalls)
templates/bootstrap.xml.tftpl         HA pair configuration applied at first boot
templates/branch-bootstrap.xml.tftpl  branch firewall configuration applied at first boot
scripts/configure.py           post-deploy config, content updates, IPsec tunnel, verification, failover test, policy sync
scripts/watch-failover.sh      read-only live load-balancer health watcher
scripts/workload-web.sh        test web server (workload startup script)
scripts/sha512_crypt.py        SHA-crypt for the PAN-OS password hash ($5$ SHA-256 is what PAN-OS accepts)
scripts/phash_helper.py        Terraform external data source wrapping the above
```
