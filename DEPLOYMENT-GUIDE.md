# Deployment Guide: VM-Series HA Pair plus an IPsec-Connected Branch Site in Google Cloud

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

**Who this is for:** anyone with access to a Google Cloud project and a Mac
terminal. You do not need to have used Terraform, Google Cloud, Palo Alto
firewalls, high availability (HA) or IPsec before. Every command is
copy-paste, and after each one this guide tells you what you should see.

**What you will end up with:** three Palo Alto firewalls in Google Cloud
(in your own project, region `us-central1` by default), in two separate sites, joined
by an encrypted tunnel:

1. **The main site: a high-availability pair.** Two firewalls in different
   zones (separate data centres in the same region), one **active** and one
   **passive**. Behind them sit two test servers, and a test web page is
   published on a public IP address.
2. **The branch site: a third firewall** in its own networks, with one test
   server behind it.
3. **A quantum-safe IPsec tunnel** between the branch firewall and the main
   site, so the test servers at each site can reach each other privately.

All three run PAN-OS 12.2.3, license themselves, and install the latest
threat protection updates.

You will then deliberately take down the active firewall at the main site
and watch the passive one take over. On the deployed stack the load
balancers switched in about 10 seconds, the web page came back in 20 to 35
seconds, and the tunnel from the branch was carrying traffic through the new
active firewall within seconds after that, without any change at the
branch.

**Time required:** about an hour, most of it waiting.
**Cost while running:** roughly **$2.50 per hour (about $60 per day)**; see
[the cost breakdown](#what-it-costs). [Part 11](#part-11--delete-everything)
deletes everything; do it when you are finished.

> Only want the HA pair? Set `deploy_branch = false` in `terraform.tfvars`
> before deploying. The branch steps in this guide then do not apply, and the
> cost drops to roughly $1.70 per hour.

---

## Table of contents

| Part | What you do | Time |
|---|---|---|
| [Part 1](#part-1--install-the-tools) | Install the tools | 10 min |
| [Part 2](#part-2--connect-gcloud-and-terraform-to-your-project) | Connect gcloud and Terraform to your project | 10 min |
| [Part 3](#part-3--preview-the-build-and-add-your-license-codes) | Preview the build and add your license codes | 10 min |
| [Part 4](#part-4--deploy) | Deploy all three firewalls | 35 min |
| [Part 5](#part-5--log-in-to-the-firewalls) | Log in to the firewalls | 5 min |
| [Part 6](#part-6--confirm-everything-is-healthy) | Confirm everything is healthy (**do not skip**) | 5 min |
| [Part 7](#part-7--prove-traffic-flows-through-the-firewalls-and-the-tunnel) | Prove traffic flows through the firewalls and the tunnel | 10 min |
| [Part 8](#part-8--the-failover-test) | **The failover test** | 15 min |
| [Part 9](#part-9--making-configuration-changes) | Making configuration changes | as needed |
| [Part 10](#part-10--troubleshooting) | Troubleshooting | as needed |
| [Part 11](#part-11--delete-everything) | Delete everything | 10 min |

---

## A three-minute explanation of what you're building

```
                                        Internet
             ┌─────────────────────────────┴──────────────────────────────┐
      branch tunnel IP                                               floating IP
             │                                         (external load balancer: sends
             │                                          traffic only to the ACTIVE firewall)
             │◄═════════════════ encrypted IPsec tunnel ═════════════════►│
             │                                                            │
 ┌───────────┴──────────────┐   ┌─────────────────────────────────────────┴─────────────┐
 │ BRANCH SITE              │   │ MAIN SITE                                             │
 │ 10.200.0.0/16            │   │ 10.100.0.0/16                                         │
 │ zone us-central1-a       │   │   us-central1-a                     us-central1-b     │
 │                          │   │   FW-A  ACTIVE   ◄── heartbeat ──►  FW-B  PASSIVE     │
 │  Branch firewall         │   │         │                                             │
 │        │                 │   │   internal load balancer 10.100.3.100                 │
 │        │                 │   │   (the test servers' next hop; also only → active)    │
 │        │                 │   │         │                                             │
 │  test server + web page  │   │   spoke-a 10.100.20.0/24        spoke-b 10.100.21.0/24│
 │  10.200.10.0/24          │   │   test server + web page        test server + web page│
 └──────────────────────────┘   └───────────────────────────────────────────────────────┘
```

### The main site: two firewalls, only one working at a time

- **FW-A** (`panw-ha-fw-a`) is in zone `us-central1-a` and starts as
  **active**.
- **FW-B** (`panw-ha-fw-b`) is in zone `us-central1-b` and starts as
  **passive**: powered on, configured, receiving a copy of FW-A's connection
  table, but passing no traffic.

Two **load balancers** sit in front of the pair. Both firewalls are members
of both, but a load balancer only sends traffic to members that pass its
**health check**:

1. **The external load balancer owns the floating IP.** One reserved public
   IP address (a *static external IP*) is the front door of the main site.
   The test web page is published on it, the test servers' outbound traffic
   leaves from it, and the branch's tunnel connects to it.
2. **The internal load balancer is the test servers' signpost.** Its address
   `10.100.3.100` is the next hop of the default route (`0.0.0.0/0`) in the
   main site's inside network. Think of a route as a signpost: "to reach the
   internet, or the other test server, or the branch, go to `10.100.3.100`."

Every 3 seconds each load balancer knocks on each firewall's door (it opens a
TCP connection to port 443). **Only the active firewall answers;** a passive
PAN-OS firewall's traffic-handling side is switched off, so it stays silent.
That is the whole trick: both load balancers always send everything to
whichever firewall is active.

When the active firewall fails, the passive one promotes itself and starts
answering the knocks. After two missed knocks (about 6 seconds) the load
balancers give up on the old one and send everything to the new one.
**Nothing calls a cloud API and nothing is rewritten**: the floating IP and
the route never change; only the load balancers' view of who is healthy
does. You will watch that happen in Part 8.

### Every network card in its own network

Google Cloud requires each network card (NIC) of a virtual machine to sit in
a **different VPC network**. So the main site is built from several VPC
networks, each with one subnet that both firewalls share (subnets in Google
Cloud span a whole region, so one subnet covers both zones):

| VPC network | Subnet | FW-A / FW-B | What it's for |
|---|---|---|---|
| `panw-ha-untrust` | `10.100.2.0/24` | `.10` / `.11` | Internet side; the external load balancer delivers here |
| `panw-ha-mgmt` | `10.100.0.0/24` | `.10` / `.11` | Management web page, the HA1 heartbeat, licensing, updates |
| `panw-ha-trust` | `10.100.3.0/24` | `.10` / `.11` | Inside; the internal load balancer `10.100.3.100` lives here |
| `panw-ha-ha2` | `10.100.1.0/24` | `.10` / `.11` | HA2: copies the connection table to the passive firewall |
| `panw-ha-spoke-a` | `10.100.20.0/24` | — | Test server A (`10.100.20.10`, zone `us-central1-a`) |
| `panw-ha-spoke-b` | `10.100.21.0/24` | — | Test server B (`10.100.21.10`, zone `us-central1-b`) |

The two **spoke** networks are connected to the trust network by **VPC
peering**, and they learn the default route (via the internal load balancer)
from it. Peering is not transitive: spoke A cannot see spoke B directly. So
even traffic **between** the two test servers goes through the active
firewall ("hub and spoke"), where it is inspected and logged.

On the pair, the order of the network cards is unusual: the first card
(`nic0`) is the internet side (`ethernet1/1`), and management is the second
(`nic1`). This is the VM-Series **management interface swap**, needed because
Google Cloud's external load balancer can only deliver to `nic0`. The other
two are `nic2` = `ethernet1/2` (trust) and `nic3` = `ethernet1/3` (HA2).

### The branch site: one firewall on its own

A separate set of networks with a single firewall (`panw-ha-branch-fw`, zone
`us-central1-a`) and a test server. It is not part of the HA pair and does
not fail over. It stands in for a remote office that needs to reach servers
at the main site. It has no load balancer and no interface swap: `nic0` is
management (`10.200.0.10`), `nic1` is `ethernet1/1` untrust
(`10.200.1.10`, with its own public IP), and `nic2` is `ethernet1/2` trust
(`10.200.2.10`). Its test server (`10.200.10.10`) lives in the branch trust
network.

### The tunnel: what joins the two

The branch firewall builds an encrypted **IPsec tunnel** across the internet
to the main site's **floating IP**. Traffic between the two sites
(`10.200.x.x` and `10.100.x.x`) goes through it. Because the branch connects
to the floating IP and not to FW-A itself, a failover at the main site means
the external load balancer simply starts delivering the tunnel's packets to
FW-B. FW-B already holds a copy of the tunnel's keys (copied over HA2), and
because both firewalls own the floating IP, those keys normally keep
working. If they don't, both ends check the tunnel every 3 seconds, and the
new active firewall builds a fresh one on its own.

The tunnel is also **quantum-safe**. Someone could record encrypted traffic
today and hope to decrypt it years from now with a quantum computer. To
stop that, the two firewalls build the tunnel's keys from three separate
ingredients: a classical key exchange, two post-quantum ML-KEM key
exchanges (the NIST standard), and an extra secret key that both firewalls
already know and never send across the internet (the *post-quantum
pre-shared key*). An attacker would have to break all three. This is why
the firewalls run PAN-OS 12.2.3: older releases lack these options.

Every test server runs a small web page showing its own private IP address,
so you can always tell which server answered and over which path.

### What it costs

Approximate on-demand prices in `us-central1`; check the Google Cloud
pricing pages for current figures:

| What | Count | Roughly, per hour |
|---|---|---|
| Firewalls (`n2-standard-16`, about $0.78/hour each) | 3 | $2.35 |
| Test servers (`e2-small`) | 3 | $0.05 |
| Load balancer forwarding rules | 2 | $0.05 |
| Public IPs in use, firewall disks | 5 IPs, 3 disks | $0.05 |
| **Total** | | **roughly $2.50** |

With `license_type = "byol"` (the default) Google charges nothing extra for
the PAN-OS software; you bring your own license. The `bundle1`/`2`/`3`
images add a per-hour software charge on top.

---

# Part 1 — Install the tools

Open the **Terminal** app on your Mac. You type commands at the prompt and
press Enter after each one.

> **Tip:** lines in grey boxes are commands. Don't type the surrounding text,
> or a leading `$` if you see one.

## 1.1 — Check what you already have

Paste this whole block and press Enter:

```bash
for t in terraform gcloud python3 curl; do
  if command -v "$t" >/dev/null 2>&1; then echo "OK      $t"; else echo "MISSING $t"; fi
done
```

You get four lines. Install anything marked `MISSING` using the sections
below, then run the check again.

## 1.2 — Homebrew (installs everything else)

If you have never used Homebrew, install it:

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```

It asks for your Mac password. Typing it shows nothing on screen; that's
normal. At the end it may print two `echo >> ~/.zprofile` commands and tell
you to run them. **Run them**, then close and reopen Terminal.

## 1.3 — Terraform

Terraform is the tool that creates the Google Cloud resources.

```bash
brew tap hashicorp/tap
brew install hashicorp/tap/terraform
terraform version
```

Expect `Terraform v1.x.x`; 1.7 or newer is needed.

## 1.4 — Google Cloud CLI (gcloud)

`gcloud` is Google's command-line tool. This project uses it to check your
project before building, to read the load balancers' health, and to reach
the test servers.

```bash
brew install --cask google-cloud-sdk
```

(Newer Homebrew versions may call it `gcloud-cli`; either name works.) Then
**close and reopen Terminal** so it is on your path, and check:

```bash
gcloud version
```

Expect a first line like `Google Cloud SDK 5xx.0.0`.

> No separate plugin is needed to reach the test servers: `gcloud` connects
> to them through Google's **Identity-Aware Proxy (IAP)** on its own (Part 7).

## 1.5 — Python 3

macOS usually has it:

```bash
python3 --version
```

Expect `Python 3.9` or newer. If it's missing: `brew install python3`.

## 1.6 — Final check

Re-run the block from step 1.1. All four lines should say `OK`.

---

# Part 2 — Connect gcloud and Terraform to your project

Two separate logins are needed, and people often miss the second:

- **`gcloud auth login`** lets the `gcloud` command act as you.
- **`gcloud auth application-default login`** creates *Application Default
  Credentials* (ADC), a credentials file that **Terraform** reads. Terraform
  does not use the first login at all.

## 2.1 — Log gcloud in

```bash
gcloud auth login
```

A browser opens. Choose the Google account that has access to the project
and click **Allow**. Terminal then prints `You are now logged in as
[you@example.com].`

## 2.2 — Choose the project

Throughout this guide, **replace `YOUR-PROJECT-ID` with your own Google
Cloud project ID** (shown on the Google Cloud console's project picker).

```bash
gcloud config set project YOUR-PROJECT-ID
```

Expect `Updated property [core/project].` (A warning that the project's
environment tag is missing is harmless.)

## 2.3 — Log Terraform in (Application Default Credentials)

```bash
gcloud auth application-default login
```

Another browser window; allow it again. **Success looks like:**

```
Credentials saved to file: [/Users/you/.config/gcloud/application_default_credentials.json]
```

## 2.4 — Verify both work

```bash
gcloud config list
gcloud projects describe YOUR-PROJECT-ID --format='value(projectId,lifecycleState)'
gcloud auth application-default print-access-token >/dev/null && echo "ADC OK"
```

**Success looks like:**

```
[core]
account = you@example.com
project = YOUR-PROJECT-ID
...
YOUR-PROJECT-ID     ACTIVE
ADC OK
```

`PERMISSION_DENIED` on the second command means this account can't see the
project. No `ADC OK` means step 2.3 didn't take; run it again. Logins expire
after a while (hours to days, depending on your organisation); when commands
start failing with `Reauthentication required` or `invalid_grant`, repeat
2.1 and 2.3.

## 2.5 — Permissions you need

You need to be able to create VPC networks, virtual machines, load
balancers, Cloud Storage buckets and service accounts, grant roles on the
project, and enable APIs. The **Owner** role (`roles/owner`) on the project
covers all of it. Without Owner, ask for these roles:

| Role | Why |
|---|---|
| Compute Admin (`roles/compute.admin`) | Networks, firewall rules, VMs, load balancers, IPs |
| Storage Admin (`roles/storage.admin`) | The bootstrap buckets |
| Service Account Admin (`roles/iam.serviceAccountAdmin`) | Creating the firewalls' and test servers' service accounts |
| Service Account User (`roles/iam.serviceAccountUser`) | Attaching those service accounts to VMs, and OS Login to the test servers |
| Project IAM Admin (`roles/resourcemanager.projectIamAdmin`) | Granting the service accounts their read-only project roles (logs, metrics, and the roles VM-Series needs to bootstrap) |
| Service Usage Admin (`roles/serviceusage.serviceUsageAdmin`) | Enabling the APIs |
| IAP-secured Tunnel User (`roles/iap.tunnelResourceAccessor`) | Reaching the test servers through IAP (Part 7) |
| Compute OS Admin Login (`roles/compute.osAdminLogin`) | Logging in to the test servers with your Google account |

Get the rights before Part 4; failing halfway is messier to clean up than
not starting. The project must also have a **billing account** linked.

## 2.6 — Check your vCPU quota now

Google Cloud caps how much compute a project may run in each region. This
trips up many first deployments, so check before building anything:

```bash
gcloud compute regions describe us-central1 --project YOUR-PROJECT-ID \
  --flatten=quotas --format='table(quotas.metric,quotas.limit,quotas.usage)' \
  | grep -E '^(METRIC|CPUS |N2_CPUS )'
```

**Success looks like** (your numbers will differ):

```
METRIC    LIMIT  USAGE
CPUS      72.0   0.0
N2_CPUS   72.0   0.0
```

**You need at least 54 free in both** (limit minus usage): three 16-vCPU
firewalls plus three 2-vCPU test servers. If either is lower, request an
increase now so it can be approved while you continue: in the Google Cloud
console go to **IAM & Admin → Quotas & System Limits**, filter for
`CPUs` and `N2 CPUs` in region `us-central1`, tick each, click
**Edit quotas** and ask for 64. It costs nothing to have headroom.

While you're there, check **Static IP addresses** (`STATIC_ADDRESSES`) in
`us-central1`: the build reserves 5 (two firewall management IPs, the
floating IP, and the branch's management and tunnel IPs).

`deploy.sh` checks the vCPU quota too and refuses to start if it's too low.
Details in [Part 10](#problem-quota-too-low-or-quota-cpus-exceeded).

## 2.7 — Check you can see the VM-Series image

Palo Alto Networks publishes the firewall images in a public Google Cloud
project called `paloaltonetworksgcp-public`:

```bash
gcloud compute images describe vmseries-flex-byol-1223 \
  --project paloaltonetworksgcp-public --format='value(name,status)'
```

**Success:** `vmseries-flex-byol-1223    READY`. An error here is covered in
[Part 10](#problem-no-vm-series-image-or-trustedimageprojects-violated).

---

# Part 3 — Add your deployment values and preview the build

Go to the project folder (wherever you unpacked or cloned it; this guide
uses `~/Downloads/panw-ha-gcp` as the example):

```bash
cd ~/Downloads/panw-ha-gcp
ls
```

You should see `deploy.sh`, `destroy.sh`, `main.tf`, `branch.tf`,
`load_balancers.tf`, `templates`, `scripts`, `README.md` and others.

Run a **dry run**. It creates no resources, costs nothing, and can be
repeated (the only thing it changes is to switch on the Google Cloud APIs
the build needs, which is free):

```bash
./deploy.sh --plan-only
```

### What happens, in order

| Stage | What it means | Good output |
|---|---|---|
| Checking prerequisites | Your tools are present; the password-hashing code passes its self-test | `password hashing self-test passed` |
| Your deployment values | `terraform.tfvars` exists, and your project ID is set in `TF_VAR_project_id`. On the first run it writes a starter file and **stops** | `project_id from $TF_VAR_project_id` |
| Checking Google Cloud access | gcloud is logged in, ADC exists, the project is reachable | your account, `project YOUR-PROJECT-ID`, `region us-central1` |
| Enabling the Google Cloud APIs | Compute Engine, Cloud Storage, IAM, IAP and OS Login are switched on | `compute, storage, iam, iap, oslogin enabled` |
| Checking the VM-Series image | The PAN-OS 12.2.3 image exists and you can see it | `image vmseries-flex-byol-1223 (license_type=byol)` |
| Checking the regional vCPU quota | Your project may run enough compute | `vCPU quota is sufficient` |
| Checking terraform.tfvars | Your license code is set | `using terraform.tfvars` |
| terraform init / validate | Downloads providers, checks the code | `Success! The configuration is valid.` |
| terraform plan | Lists what would be created | `Plan: NN to add, 0 to change, 0 to destroy.` |

The quota stage shows a line per quota, for example:

```
  CPUS      need 54 (2 x n2-standard-16 + branch n2-standard-16 + 3 x e2-small), available 72 of 72
  N2_CPUS   need 54 (2 x n2-standard-16 + branch n2-standard-16 + 3 x e2-small), available 72 of 72
  vCPU quota is sufficient
```

**On the very first run it stops early, on purpose**, after writing a
starter `terraform.tfvars`:

```
==> Your deployment values (terraform.tfvars)
  Wrote a starter terraform.tfvars (management locked to <your IP>/32).
  Edit it: set panos_auth_codes; export TF_VAR_project_id; then run ./deploy.sh again.
```

Fill in your values (3.1) and run it again. Until you do, it stops with
`No Google Cloud project set` or `panos_auth_codes is not set in
terraform.tfvars`.

When it gets all the way through, it ends with
`Plan written to ./tfplan. Apply with: terraform apply tfplan` and nothing
has been built. The exact number to add varies by version (well over 100
with the branch site); what matters is **`0 to destroy`** and no red
`Error:`.

## 3.1 — Your deployment values (required)

Nothing specific to you is stored in this project's code. Your **Google
Cloud project ID** lives in an environment variable in your shell profile,
outside this folder. Your **license auth code(s)** go only in
`terraform.tfvars`, which is git-ignored: it never leaves your machine and is
never committed or pushed. Do not put either in any other file.

Open your settings file:

```bash
open -e terraform.tfvars
```

**1. Your project ID (required).** Add it to your shell profile, then open a
new terminal window so it takes effect:

```bash
echo 'export TF_VAR_project_id="YOUR-PROJECT-ID"' >> ~/.zshrc
```

Terraform reads `TF_VAR_project_id` as its `project_id` setting. Check it
with `echo $TF_VAR_project_id`. Leave `project_id` **out** of
`terraform.tfvars`: a value there would override the environment variable,
and `deploy.sh` stops if the two disagree.

**2. Your license auth code(s) (required for BYOL).** Each firewall licenses
itself with Palo Alto the first time it starts, using an **auth code** from
the Palo Alto Customer Support Portal. Choose one of these:

- **One code for all three firewalls.** Put it on the `panos_auth_codes`
  line. The code must have **three** seats (FW-A, FW-B and the branch).
  ```hcl
  panos_auth_codes = "YOUR-AUTH-CODE"
  ```
- **A separate code for the branch.** The main code then needs only two
  seats.
  ```hcl
  panos_auth_codes  = "YOUR-AUTH-CODE"
  branch_auth_codes = "YOUR-BRANCH-AUTH-CODE"
  ```

`deploy.sh` prints a `NOTE` when the branch is reusing `panos_auth_codes`, as
a reminder about the seat count.

Everything else in `terraform.tfvars` is optional; `terraform.tfvars.example`
lists every setting with its default. The admin password, SSH key, IPsec
pre-shared key and post-quantum pre-shared key are generated for you into
`.secrets/`, which is git-ignored too.

> **The firewall size must match the license.** The firewalls are
> `n2-standard-16` (16 vCPUs, 64 GB memory), sized for the VM-700 model. The
> virtual machine must be at least as large as the model your auth code
> licenses, or PAN-OS refuses the license and never finishes starting. To use
> a smaller model, change both the code and `machine_type` (for example
> `n2-standard-4` for VM-300, `n2-standard-8` for VM-500).

> **Threat updates need subscriptions.** Each firewall installs the latest
> Applications and Threats package, plus Antivirus and WildFire if its
> license includes those subscriptions. Without them it installs what it
> can and tells you what it skipped.

## 3.2 — Who can reach the firewalls' management pages

Two settings in `terraform.tfvars` decide who can reach the web pages and
command line of all three firewalls:

| Setting | Default | Allows |
|---|---|---|
| `mgmt_allowed_cidrs` | the public IP `deploy.sh` detected | HTTPS (web page) and SSH |
| `admin_workstation_cidrs` | `["0.0.0.0/1", "128.0.0.0/1"]` | **everything, from anywhere** ("Admin Workstation" rule) |

Both go into **VPC firewall rules** on the management networks
(`panw-ha-mgmt-admin` and `panw-ha-mgmt-admin-workstation`, and the
`panw-ha-branch-…` equivalents) **and** into each firewall's own allowlist
(PAN-OS "permitted IP" list).

**Why the default is so wide:** on corporate networks that route through a
cloud proxy such as Prisma Access, your public IP can differ per website, so
the IP `deploy.sh` detects may not be the IP the firewall sees, and a
narrow rule would lock you out. If you're on a normal home or office
connection with a stable IP, narrow it before deploying:

```hcl
admin_workstation_cidrs = ["203.0.113.45/32"]
```

(`/32` is one address; `/24` is 256.)

> **Decide before you deploy.** The VPC firewall rules can be changed at any
> time with `terraform apply`, but the firewall's own permitted-IP list is
> written into its configuration at **first boot** only. Opening it up later
> means changing it on each firewall by hand (see
> [Part 10](#problem-cant-reach-the-firewall-web-pages)).

> **If your organisation runs automatic security remediation in Google
> Cloud,** expect it to act on any VPC firewall rule that allows `0.0.0.0/0`
> to SSH (22) or HTTPS (443), for example by deleting or narrowing the rule.
> If it ever locks you out,
> [Part 10](#problem-cant-reach-the-firewall-web-pages) has a way back in
> that needs no firewall rules at all.

Run `./deploy.sh --plan-only` once more and confirm it reaches the plan.

---

# Part 4 — Deploy

### Before you start

- Allow about **35 minutes**: a few minutes for Terraform, 10 to 20 for the
  firewalls to boot, then several minutes of configuration and threat
  updates.
- **Don't let your Mac sleep or close Terminal** during it.
- If it dies partway, that's recoverable: see
  [Part 10](#problem-terraform-apply-failed-partway-through).

### Run it

```bash
./deploy.sh
```

It repeats the Part 3 checks, shows the plan and stops:

```
About to create a VM-Series HA pair in us-central1 of project YOUR-PROJECT-ID.
Plus a branch site with a third firewall (n2-standard-16) and an IPsec tunnel.
Three firewalls plus load balancers and public IPs; this costs real money per hour.
Type 'yes' to continue:
```

Type `yes` and press Enter.

### Stage 1 — Terraform builds the Google Cloud resources (several minutes)

A long stream of lines like:

```
google_compute_network.hub["trust"]: Creating...
google_compute_network.branch["untrust"]: Creating...
google_storage_bucket.bootstrap["a"]: Creation complete after 2s
google_compute_instance.fw["a"]: Still creating... [10s elapsed]
google_compute_instance.branch_fw[0]: Still creating... [10s elapsed]
google_compute_forwarding_rule.untrust: Creating...
```

`hub`, `spoke` and `fw[...]` are the main site; anything named `branch` is
the branch site; `forwarding_rule`, `backend_service` and `health_check` are
the load balancers. `Still creating...` is normal. Stage 1 ends with
`Apply complete! Resources: NN added, 0 changed, 0 destroyed.`

### Stage 2 — The firewalls boot (10 to 20 minutes)

`deploy.sh` now runs `scripts/configure.py`, which waits for each firewall in
turn:

```
==> Connecting to the firewall pair
  ... waiting for panw-ha-fw-a @ <fw-a mgmt IP> - unreachable (URLError) (38m40s left)
```

**This sits there for a long time, and that is correct.** On first boot a
VM-Series firewall starts PAN-OS, downloads its configuration from its own
Cloud Storage bucket (the *bootstrap* package), applies it, redeems its
license with Palo Alto, and reboots. The status moves from `unreachable` to
`API not ready` to logged in. All three boot at the same time, so by the
time FW-A answers the others are usually ready too. The script gives up
after 40 minutes per firewall.

### Stage 3 — Configuration and verification (several minutes)

Once the firewalls answer, `configure.py` works through them. In the output
below, values in angle brackets such as `<floating IP>` are your own public
IPs, and version numbers will differ:

```
  [ ok ] panw-ha-fw-a @ <fw-a mgmt IP> authenticated
  [ ok ] panw-ha-fw-b @ <fw-b mgmt IP> authenticated
  [ ok ] panw-ha-branch-fw @ <branch mgmt IP> authenticated

==> Licensing
  panw-ha-fw-a: license PA-VM                              expires ...
  ...
  panw-ha-branch-fw: license Advanced Threat Prevention    expires ...

==> Content updates on panw-ha-fw-a
  panw-ha-fw-a: downloading Applications and Threats 9xxx-xxxxx
  panw-ha-fw-a: installing Applications and Threats 9xxx-xxxxx
  [ ok ] panw-ha-fw-a: Applications and Threats 9xxx-xxxxx installed
  ...                                             (then Antivirus and WildFire)
  [ ok ] panw-ha-fw-a: commit complete
  [ ok ] panw-ha-fw-a: recurring updates scheduled for content, anti-virus, wildfire

==> Content updates on panw-ha-fw-b
  ...                                             (the same)
==> Content updates on panw-ha-branch-fw
  ...                                             (the same)

==> IPsec tunnel: <branch tunnel IP> (branch) <-> <floating IP> (HA pair floating IP)
  [ ok ] panw-ha-fw-a: monitor-profile 'panw-tunnel-monitor'
  [ ok ] panw-ha-fw-a: ike-crypto-profiles 'panw-ike-aes256'
  ...
  [ ok ] panw-ha-fw-a: gateway 'branch-gw'
  [ ok ] panw-ha-fw-a: ipsec 'to-branch'
  ...
  [ ok ] panw-ha-fw-a: commit complete
  ...                                             (the same on panw-ha-fw-b)
  [ ok ] panw-ha-branch-fw: gateway 'hub-gw'
  [ ok ] panw-ha-branch-fw: ipsec 'to-hub'
  ...
  [ ok ] panw-ha-branch-fw: commit complete

==> Inbound publishing (floating IP -> 10.100.20.10)
  [ ok ] panw-ha-fw-a: nat rule 'inbound-dnat' -> 10.100.20.10
  [ ok ] panw-ha-fw-a: security rule 'allow-inbound' -> 10.100.20.10
  [ ok ] panw-ha-fw-a: commit complete

==> Policy sync (active -> passive)
  Source panw-ha-fw-a (active) -> target panw-ha-fw-b (passive)
  [ ok ] shared: already identical
  [ ok ] vsys: copied to panw-ha-fw-b
  [ ok ] panw-ha-fw-b: commit complete

==> HA state
  [ ok ] panw-ha-fw-a: local=active peer=passive running-sync=not synchronized
  [ ok ] panw-ha-fw-b: local=passive peer=active running-sync=not synchronized
  [ ok ] Exactly one active (panw-ha-fw-a) and one passive (panw-ha-fw-b)

==> Firewall next hops
  [ ok ] panw-ha-fw-a: 0.0.0.0/0 via 10.100.2.1
  [ ok ] panw-ha-fw-a: 10.100.0.0/16 via 10.100.3.1
  [ ok ] panw-ha-fw-a: 35.191.0.0/16 via 10.100.3.1
  [ ok ] panw-ha-fw-a: 130.211.0.0/22 via 10.100.3.1
  [ ok ] panw-ha-fw-b: 0.0.0.0/0 via 10.100.2.1
  ...                                             (the same for panw-ha-fw-b)

==> Load balancer health (floating IP and workload next hop)
  [ ok ] panw-ha-trust (next hop 10.100.3.100): panw-ha-fw-a=HEALTHY, panw-ha-fw-b=UNHEALTHY
  [ ok ] panw-ha-untrust (floating IP <floating IP>): panw-ha-fw-a=HEALTHY, panw-ha-fw-b=UNHEALTHY

==> Published web server
  [ ok ] http://<floating IP>/ answered from 10.100.20.10

==> IPsec tunnel
  panw-ha-branch-fw: no IPsec SA yet; initiating
  [ ok ] panw-ha-branch-fw: IPsec SA for to-hub is up
  [ ok ] panw-ha-fw-a (active): IPsec SA for to-branch is up
  [ ok ] Branch workload -> http://10.100.20.10/ over the tunnel answered from 10.100.20.10

==> Summary
  panw-ha-fw-a     active    https://<fw-a mgmt IP>  (zone us-central1-a)
  panw-ha-fw-b     passive   https://<fw-b mgmt IP>  (zone us-central1-b)
  panw-ha-branch-fw branch    https://<branch mgmt IP>  (zone us-central1-a)
  floating service IP : <floating IP> (external NLB panw-ha-untrust)
  workload next hop   : 10.100.3.100 (internal NLB panw-ha-trust)
  IPsec tunnel        : <branch tunnel IP> (branch) <-> <floating IP>, 10.200.0.0/16 <-> 10.100.0.0/16
```

**That's success:** every line `[ ok ]`, one firewall `active` and one
`passive`, **only the active firewall `HEALTHY`** on both load balancers, and
the tunnel's last line answered from a main-site test server.

> **`UNHEALTHY` for the passive firewall is correct.** It is how the load
> balancers know not to send it anything. Two `HEALTHY` firewalls would be
> the problem.

> **`running-sync=not synchronized` is expected.** The firewalls' built-in
> config sync is deliberately off in this design (Part 9 explains why). It
> is not an error.

> **`[warn] Could not run the end-to-end check over IAP SSH`?** The tunnel
> check logs in to the branch test server through IAP. Either the server had
> not finished booting, or your account lacks the IAP / OS Login roles from
> step 2.5. Wait a couple of minutes and run
> `python3 scripts/configure.py --verify-only`; if it persists, see
> [Part 10](#problem-iap-ssh-to-a-test-server-fails).

At the very end, `deploy.sh` prints `Deployment complete.`, every Terraform
output, the username and password, and some next steps.

---

# Part 5 — Log in to the firewalls

## 5.1 — Addresses, username and password

```bash
terraform output firewall_management_urls          # FW-A and FW-B
terraform output branch_firewall_management_url    # branch firewall
terraform output admin_username
cat .secrets/admin_password
```

The username is **`pandmin`** (not `admin`) on all three firewalls, with the
same password. The password exists only in that file; keep it. To copy it
to the clipboard without showing it: `pbcopy < .secrets/admin_password`.

## 5.2 — Open the web interface

Paste the FW-A URL into your browser. **You'll get a security warning**
("Your connection is not private" or similar). That's expected: the firewall
uses a self-signed certificate.

- **Chrome/Edge:** **Advanced** → **Proceed to … (unsafe)**
- **Safari:** **Show Details** → **visit this website** → **Visit Website**
- **Firefox:** **Advanced** → **Accept the Risk and Continue**

Log in with `pandmin` and the password. You land on the **Dashboard**; the
tabs across the top are Dashboard, ACC, Monitor, Policies, Objects, Network,
Device.

> **The page won't load at all** (a timeout rather than a certificate
> warning)? See
> [Part 10](#problem-cant-reach-the-firewall-web-pages).

## 5.3 — Main site: the High Availability widget

On FW-A's Dashboard, find the **High Availability** widget (if it's missing:
**Widgets** dropdown → **System** → **High Availability**). It shows:

- **Local:** `Active`, **Peer:** `Passive`
- **HA1** and **HA2:** `Up`
- **Running Config:** `Synchronized` or not; either is fine here

Log in to **FW-B** in another tab. Its widget is the mirror image:
**Local: Passive**, **Peer: Active**.

Two pages show the load balancer side of the design, if you're curious:

- **Network → Interfaces → Loopback:** `loopback.1` carries the floating IP,
  `loopback.2` carries `10.100.3.100`. These are the addresses the load
  balancers' health checks knock on.
- **Network → Network Profiles → Interface Mgmt:** the `lb-health` profile,
  which lets those loopbacks answer on port 443, but only to Google's
  health-check ranges.

## 5.4 — Branch site: tunnel and threat updates

Log in to the branch firewall in a third tab. It has no HA widget; it is a
standalone firewall. Two pages are worth a look:

- **Network → IPSec Tunnels:** `to-hub`, with green status icons. On FW-A
  the same page shows `to-branch`.
- **Quantum-safe keys (optional, CLI):** `show vpn ike-sa gateway hub-gw`
  lists the algorithms in use. Look for `DH20+PPK` and
  `ML-KEM-768/ML-KEM-1024`. `show vpn ipsec-sa tunnel to-hub` shows
  `DH20/ML-KEM-768`.
- **Device → Dynamic Updates:** the Applications and Threats, Antivirus and
  WildFire versions marked **Currently Installed**, and a **Schedule** on
  each.

## 5.5 — Command line access (optional)

Two accounts exist on each firewall:

| Account | Logs in with | Use for |
|---|---|---|
| `pandmin` | password | Web UI, API, SSH, serial console |
| `admin` | SSH key `.secrets/panw-ha-key.pem` only | Emergency CLI access; it cannot be locked out by a password problem |

```bash
ssh -i .secrets/panw-ha-key.pem admin@<firewall management IP>
```

Useful on the branch: `show vpn ipsec-sa` lists the tunnel's security
associations.

If SSH times out or hangs (many corporate networks block outbound SSH), use
the **serial console** instead. It goes through Google's API over HTTPS, so
it needs no firewall rules and no SSH from your network:

```bash
gcloud compute connect-to-serial-port panw-ha-fw-a --zone us-central1-a
```

Press Enter once or twice to get a login prompt and log in as `pandmin`. To
leave, type `~.` at the start of a line. (Use `panw-ha-fw-b --zone
us-central1-b` or `panw-ha-branch-fw --zone us-central1-a` for the others.)

---

# Part 6 — Confirm everything is healthy

Failing over an unhealthy pair just takes your traffic down. Spend five
minutes here.

```bash
python3 scripts/configure.py --verify-only
```

This changes no configuration; run it as often as you like. Check:

| # | Check | Section of the output | Required |
|---|---|---|---|
| 1 | One active, one passive | HA state | Exactly one of each, never two active |
| 2 | All three firewalls licensed | Licensing | Entries with future expiry dates for each |
| 3 | Each firewall's routes use the right gateways | Firewall next hops | All `[ ok ]` (`10.100.2.1` on untrust, `10.100.3.1` on trust, for both firewalls) |
| 4 | The load balancers send traffic to the active firewall only | Load balancer health | Both `[ ok ]`: the active firewall `HEALTHY`, the passive one `UNHEALTHY` |
| 5 | The web page answers | Published web server | `answered from 10.100.20.10` |
| 6 | The tunnel is up, quantum-safe, and carries traffic | IPsec tunnel | `IPsec SA for to-hub is up`, `quantum-safe: DH20 + ML-KEM-768 + ML-KEM-1024 + PPK` for the branch and the active firewall, and `answered from 10.100.20.10` |

**All six must pass before Part 8.** If one doesn't, find it in
[Part 10](#part-10--troubleshooting).

You can also ask Google Cloud directly which firewall each load balancer is
using:

```bash
gcloud compute backend-services get-health panw-ha-untrust --region us-central1 \
  --format='table(status.healthStatus[].instance.basename(),status.healthStatus[].healthState)'
```

One line says `panw-ha-fw-a  HEALTHY`, the other `panw-ha-fw-b  UNHEALTHY`.
Replace `panw-ha-untrust` with `panw-ha-trust` for the internal load
balancer.

---

# Part 7 — Prove traffic flows through the firewalls and the tunnel

## 7.1 — Inbound: open the web page

```bash
terraform output floating_service_ip
```

Open `http://<that IP>/` in a browser (plain `http`, not `https`). You see a
page whose heading is `10.100.20.10`, with the server's name
(`panw-ha-workload-a`) and zone underneath. That request went internet →
floating IP → external load balancer → active firewall → test server, and
back.

For scripts, `http://<floating IP>/ip` returns just the IP.

## 7.2 — Outbound: ask a main-site test server for its public IP

The test servers have no public IP of their own, so the only way they can
reach the internet is through a firewall. You reach them with `gcloud
compute ssh` through **Identity-Aware Proxy (IAP)**: Google's proxy carries
the SSH connection to the server's private address, and **OS Login** lets
you in with your Google account, so no SSH keys are stored in the project
and no public IP is needed.

```bash
gcloud compute ssh panw-ha-workload-a --zone us-central1-a --tunnel-through-iap \
  --command 'curl -s --max-time 10 https://api.ipify.org; echo'
```

The first time, `gcloud` creates an SSH key for you
(`~/.ssh/google_compute_engine`) and asks for a passphrase; just press Enter
twice for none. It may also print a line about uploading the key to OS
Login, and a tip about installing NumPy for better IAP performance. Both are
harmless.

**Success:** the command prints the **floating IP** from 7.1. The server's
internet traffic goes to the internal load balancer, then the active
firewall, and leaves translated to the floating IP. After a failover it is
still the floating IP, now on the other firewall.

> **`Permission denied (publickey)` or `failed to connect to backend`?** See
> [Part 10](#problem-iap-ssh-to-a-test-server-fails).

Prefer an interactive shell on the server? Leave off the `--command` part:
`gcloud compute ssh panw-ha-workload-a --zone us-central1-a
--tunnel-through-iap` (type `exit` to leave).

## 7.3 — East-west: test server A to test server B

The two main-site test servers are in separate, unconnected networks (spoke
A and spoke B). The only route between them is the default route via the
active firewall:

```bash
gcloud compute ssh panw-ha-workload-a --zone us-central1-a --tunnel-through-iap \
  --command 'curl -s --max-time 10 http://10.100.21.10/ip'
```

**Success:** `10.100.21.10`, test server B's own address. The request went
server A → internal load balancer → active firewall → server B, and back.

## 7.4 — Across the tunnel: main site to branch

Now ask the same main-site test server to fetch the **branch** test server's
web page. The branch server has only a private address (`10.200.10.10`),
which the internet cannot reach, so the only way the request can get there
is through the tunnel:

```bash
BRANCH_IP=$(terraform output -raw branch_workload_private_ip)
gcloud compute ssh panw-ha-workload-a --zone us-central1-a --tunnel-through-iap \
  --command "curl -s --max-time 10 http://$BRANCH_IP/ip"
```

**Success:** `10.200.10.10`, the branch server's own address. The request
went main-site server → active firewall → tunnel → branch firewall → branch
server, and back.

`configure.py` tests the other direction (branch to main site) every time it
runs: that is the `Branch workload -> … answered from …` line. To try it
yourself:

```bash
gcloud compute ssh panw-ha-branch-workload --zone us-central1-a --tunnel-through-iap \
  --command 'curl -s --max-time 10 http://10.100.20.10/ip'
```

## 7.5 — See it on the firewalls

- **FW-A → Monitor → Traffic.** Your web request (rule `allow-inbound`), the
  server's outbound traffic (rule `allow-outbound`), server A to server B
  (rule `allow-east-west`, zone `trust` to zone `trust`), and the request to
  the branch (rule `allow-site-to-site`, zone `trust` to zone `vpn`).
- **Branch firewall → Monitor → Traffic.** The same request arriving from
  the tunnel (rule `allow-site-to-site`, zone `vpn` to zone `trust`), and
  the tunnel-monitor pings (rule `allow-tunnel-monitor`).

The load balancers' health checks are allowed by rule `allow-health-checks`,
which deliberately does not log (it would add a log line every few seconds).
Logs can take 30 seconds to appear.

---

# Part 8 — The failover test

### What you are testing

That when the active firewall stops, the passive one becomes active, both
load balancers notice and send everything to it, and traffic resumes, with
nobody touching anything. Then that the branch's tunnel works on the new
active firewall, again with nobody touching anything.

### What success looks like

The times below were measured in two failover tests on the deployed stack;
yours will be close.

1. The passive firewall becomes `active` within a few seconds.
2. Both load balancers mark the old firewall unhealthy and the new one
   healthy: about **10 seconds** after the suspend (two missed health checks
   3 seconds apart, and two successful ones on the new firewall).
3. The web page answers again, from the **same** server: **20 to 35
   seconds** after the suspend.
4. The tunnel carries traffic between the sites through the new active
   firewall within **0 to 17 seconds** after that: the security
   associations it inherited are addressed to the floating IP, which it
   owns too, so nothing has to be renegotiated.

**Connections that were open during the failover may be reset**, so clients
reconnect; new connections work as soon as the load balancers switch.
Inbound web connections are always reset, because each firewall translates
them to its own inside address. For the tunnel, the new active firewall
already holds copies of the tunnel's keys, made over HA2, and because those
keys belong to the floating IP, which it also owns, they normally keep
working. If they don't, its tunnel check fails after about 15 seconds and it
builds a fresh tunnel.

### What happens afterwards

The restored firewall comes back as the **standby**; the other one stays
active. That's deliberate ("preemption" is off): a firewall that grabbed the
active role back while the load balancers were still settling on its peer
would make traffic bounce between the two. To fail back, run the test
again.

### Is this safe?

Yes. Suspending a firewall is a reversible software state; nothing is
deleted or stopped. The script always restores the suspended firewall, even
if it is interrupted. The branch firewall is never touched.

---

## Test 1 — Automated (do this first)

Optional but worthwhile: in a **second** Terminal window (⌘N) run the live
load-balancer watcher and leave it visible:

```bash
cd ~/Downloads/panw-ha-gcp
./scripts/watch-failover.sh
```

It shows the health of both firewalls on both load balancers, and prints a
new block every time that changes:

```
Watching load-balancer backend health in YOUR-PROJECT-ID / us-central1
  trust: panw-ha-trust
  untrust: panw-ha-untrust

Polling every 2s. Ctrl-C to stop. Nothing is modified.

[hh:mm:ss] baseline -- backend health:
           trust    panw-ha-fw-a             HEALTHY
           trust    panw-ha-fw-b             UNHEALTHY
           untrust  panw-ha-fw-a             HEALTHY
           untrust  panw-ha-fw-b             UNHEALTHY
```

Then in the first window:

```bash
python3 scripts/configure.py --failover-test
```

It re-checks health first and refuses to run if the pair isn't healthy.

### What you'll see (end of the output)

```
==> Failover test

==> HA state
  [ ok ] panw-ha-fw-a: local=active peer=passive running-sync=not synchronized
  [ ok ] panw-ha-fw-b: local=passive peer=active running-sync=not synchronized
  [ ok ] Exactly one active (panw-ha-fw-a) and one passive (panw-ha-fw-b)
  [ ok ] Before: http://<floating IP>/ -> 10.100.20.10
  Active node is panw-ha-fw-a. Suspending it...
  [ ok ] Suspend issued on panw-ha-fw-a
  [ ok ] Both load balancers moved off panw-ha-fw-a after ~Ns -> now panw-ha-fw-b
  [ ok ] After: http://<floating IP>/ -> 10.100.20.10, ~Ns after the suspend
  Restoring panw-ha-fw-a to functional state...
  [ ok ] panw-ha-fw-a returned to functional
  panw-ha-fw-a is now the standby. Run --failover-test again to fail back.

==> IPsec tunnel
  [ ok ] panw-ha-branch-fw: IPsec SA for to-hub is up
  [ ok ] panw-ha-fw-b (active): IPsec SA for to-branch is up
  [ ok ] Branch workload -> http://10.100.20.10/ over the tunnel answered from 10.100.20.10

==> Summary
  panw-ha-fw-a     initial   https://<fw-a mgmt IP>  (zone us-central1-a)
  panw-ha-fw-b     active    https://<fw-b mgmt IP>  (zone us-central1-b)
  panw-ha-branch-fw branch    https://<branch mgmt IP>  (zone us-central1-a)
  ...
```

`~Ns` is where your measured seconds appear. The lines that matter:

- `Both load balancers moved off … -> now …`: both the external load
  balancer (floating IP) and the internal one (the test servers' next hop)
  now have only the other firewall as healthy.
- `After: … -> 10.100.20.10, ~Ns after the suspend`: the web page came back
  through the other firewall, from the same server.
- `panw-ha-fw-b (active): IPsec SA for to-branch is up` and the
  `Branch workload …` line: the tunnel now ends on FW-B and carries traffic.

`initial` in the summary is the restored firewall rejoining; a few seconds
later it reads `passive`. The SA lines read `up` straight away, because the
new active firewall holds the copied keys. Only the `Branch workload` line
proves traffic flows. If the tunnel had to be rebuilt, you'll see
`waiting for traffic over the tunnel...` and then `(after ~Ns)` on the
`Branch workload` line; the script waits up to three minutes.

Meanwhile the watcher window shows one or two blocks like:

```
[hh:mm:ss] *** HEALTH CHANGED *** (Ns since the last change)
           trust    panw-ha-fw-a             UNHEALTHY
           trust    panw-ha-fw-b             HEALTHY
           untrust  panw-ha-fw-a             UNHEALTHY
           untrust  panw-ha-fw-b             HEALTHY
```

You may briefly see **both** firewalls `UNHEALTHY`: the old one has stopped
answering but the new one has not yet passed two checks. That gap is the
outage. (The watcher's "seconds since the last change" counts from its
previous block, not from the suspend.)

### Fail back

Run the same command again. It suspends FW-B, the load balancers switch back
to FW-A, FW-B is left as standby, and the tunnel is checked again:

```bash
python3 scripts/configure.py --failover-test
```

Press **Ctrl-C** in the watcher window when you're done.

### If the load balancers never switch

```
[FAIL] The load balancers still do not have the peer as their only healthy backend after 180s. ...
```

See [Part 10](#problem-ha-fails-over-but-the-load-balancers-dont-follow).

---

## Test 2 — By hand, watching it happen

1. Start `./scripts/watch-failover.sh` in a second window, and open
   `http://<floating IP>/` in a browser. Open the branch firewall's
   **Network → IPSec Tunnels** page in another tab.
2. On the **active** firewall's web UI: **Device → High Availability →
   Operational Commands → Suspend local device** → **OK**.
3. Watch the watcher: within seconds it prints `*** HEALTH CHANGED ***`, with
   the other firewall `HEALTHY` on both load balancers. Refresh the web
   page: same server IP.
4. On the other firewall, the Dashboard HA widget now reads **Local: Active**
   (refresh if stale). Its **Network → IPSec Tunnels** page shows
   `to-branch` green; refresh the branch's page to confirm `to-hub` is green.
5. Bring the suspended firewall back: on it, **Device → High Availability →
   Operational Commands → Make local device functional** → **OK**. It
   returns as **passive** and stays `UNHEALTHY` in the watcher.
6. Run `python3 scripts/configure.py --verify-only` and confirm everything is
   `[ ok ]`.

To fail back by hand, repeat steps 2 to 5 on the firewall that is now active.

---

## Optional — Test 3: a hard failure

Suspending is graceful. To simulate the active firewall dying outright, stop
its virtual machine (this example stops FW-A; check which one is active
first):

```bash
gcloud compute instances stop panw-ha-fw-a --zone us-central1-a
```

The other firewall detects the lost heartbeat and takes over, a few seconds
slower than Test 1, and the load balancers follow it. Bring FW-A back:

```bash
gcloud compute instances start panw-ha-fw-a --zone us-central1-a
```

It needs several minutes to boot and rejoin as passive. All its addresses
are reserved, so it comes back with the same ones. Re-run `--verify-only`
until everything is `[ ok ]`.

---

# Part 9 — Making configuration changes

### Policy changes at the main site (rules, NAT, objects, zones, profiles)

1. Make the change on the **active** firewall, in the web UI or CLI, and
   **Commit** it.
2. Copy it to the passive firewall:
   ```bash
   python3 scripts/configure.py --sync-config
   ```

```
==> Policy sync (active -> passive)
  Source panw-ha-fw-a (active) -> target panw-ha-fw-b (passive)
  [ ok ] shared: already identical
  [ ok ] vsys: copied to panw-ha-fw-b
  [ ok ] panw-ha-fw-b: commit complete
```

It works out which firewall is active, so it works the same after a failover.
It refuses to run if the passive firewall has its own uncommitted changes,
and warns if the active one does (only **committed** config is copied).

**Don't delete or change `allow-health-checks`**, the `lb-health` profile or
the loopbacks: without them neither firewall answers the health checks, both
show `UNHEALTHY`, and the load balancers have nowhere to send traffic.

### Why not the firewalls' built-in HA config sync?

In this design each firewall's network configuration (interfaces, the two
virtual routers, the IPsec tunnel) is managed per firewall, by Terraform at
first boot and by `configure.py` afterwards. Built-in sync copies the whole
network configuration from one firewall to the other, behind those tools'
backs, so it is deliberately off. `--sync-config` copies only policy (never
network, HA, management or admin settings). Session sync over HA2 stays on.

### Network changes at the main site (interfaces, virtual routers, IPsec)

These are per-firewall. Make them on **each** firewall of the pair
separately, then run `python3 scripts/configure.py --verify-only` and check
**Firewall next hops** and **Load balancer health**. Next hops must be on the
interface's own subnet: Google Cloud only answers for the subnet's gateway
(`10.100.2.1` on untrust, `10.100.3.1` on trust). This includes the tunnel's
settings: `configure.py` set them on both firewalls, and any change must be
made on both too.

Each firewall has **two virtual routers**, which is unusual:

- `default` holds `ethernet1/1` (untrust), `loopback.1` (the floating IP)
  and the tunnel to the branch.
- `trust` holds `ethernet1/2` (trust) and `loopback.2` (`10.100.3.100`).

Both load balancers' health checks come from the same Google address range
(`35.191.0.0/16`), but the replies must leave on different interfaces:
replies to the internal load balancer on trust, replies to the external one
on untrust. Two virtual routers, each with its own routes, make that work.

### Changes at the branch

The branch firewall is standalone. Change it directly and commit; nothing
is copied to or from it.

### Publishing something else

The test web page is published by `configure.py` (one rule, `inbound-dnat`,
on the floating IP). To publish a different host or service, set these in
`terraform.tfvars`, then run `terraform apply` and
`python3 scripts/configure.py`:

```hcl
inbound_target_ip = "10.100.21.10"   # empty = the first test server
inbound_service   = "service-http"   # a PAN-OS service object
# enable_inbound_dnat = false        # to publish nothing
```

Avoid publishing TCP 443 on the floating IP: the external load balancer's
health check uses that port on that address.

---

# Part 10 — Troubleshooting

## Problem: `./deploy.sh: Permission denied`

```bash
chmod +x deploy.sh destroy.sh scripts/*.sh
```

## Problem: `No Application Default Credentials for Terraform`

`deploy.sh` stops with this when Terraform has no credentials. Terraform
doesn't use your `gcloud auth login`; it needs its own:

```bash
gcloud auth application-default login
```

The same fix applies if `terraform plan` fails with `could not find default
credentials` or `oauth2: "invalid_grant"`.

## Problem: `gcloud is not logged in` or `Reauthentication required`

```bash
gcloud auth login
```

If this happens during `--failover-test`, the script keeps retrying and
still restores the suspended firewall.

## Problem: `cannot access project 'YOUR-PROJECT-ID'`

The logged-in account can't see the project. Check `gcloud config get-value
account` is the account you expect, and `echo $TF_VAR_project_id` shows
the right project. If you have several Google accounts, `gcloud auth login` again with
the right one.

## Problem: `API has not been used in project … or it is disabled`

`deploy.sh` enables the APIs it needs, but enabling can take a minute or two
to take effect, and it needs the Service Usage Admin role. Enable them by
hand and wait two minutes:

```bash
gcloud services enable compute.googleapis.com storage.googleapis.com \
  iam.googleapis.com iap.googleapis.com oslogin.googleapis.com --project YOUR-PROJECT-ID
```

If it fails with `Billing account for project … is not found` or similar,
the project has no billing account linked; ask its owner.

## Problem: `QUOTA TOO LOW` or `Quota 'CPUS' exceeded`

Your project's compute limit in `us-central1` is too low; it's not a fault
in the deployment. Terraform's error names the quota, for example
`Quota 'N2_CPUS' exceeded. Limit: 24.0 in region us-central1.` This build
needs 54 vCPUs in both `CPUS` and `N2_CPUS`:

| What | Count | vCPUs each | Total |
|---|---|---|---|
| Main-site firewalls (`n2-standard-16`) | 2 | 16 | 32 |
| Branch firewall (`n2-standard-16`) | 1 | 16 | 16 |
| Test servers (`e2-small`) | 3 | 2 | 6 |

Request an increase in the console: **IAM & Admin → Quotas & System
Limits**, filter for `CPUs` and `N2 CPUs` in `us-central1`, select them,
**Edit quotas**, ask for 64. Approval is often quick, but can take longer
for new projects. The same page covers `Quota 'STATIC_ADDRESSES' exceeded`
(this build reserves 5 public IPs) and `IN_USE_ADDRESSES`.

Then re-run `./deploy.sh`; Terraform reuses what it already built.
`deploy_branch = false` brings the requirement down to 36.

> **Smaller firewalls?** Only with a matching license. The machine must be at
> least as large as the VM-Series model the auth code licenses; if it is
> smaller, PAN-OS refuses the license and never finishes starting. The
> branch's size is `branch_machine_type` (empty = same as the pair).

## Problem: `No VM-Series image` or `trustedImageProjects` violated

- **`No VM-Series image 'vmseries-flex-byol-1223' in paloaltonetworksgcp-public`**
  from `deploy.sh`: the release name is wrong, or you can't read the public
  image project. List what's available:
  ```bash
  gcloud compute images list --project paloaltonetworksgcp-public \
    --no-standard-images --filter='name~vmseries-flex-byol'
  ```
  and set `panos_version` (and `panos_config_version` to the matching
  `major.minor.0`) in `terraform.tfvars`.
- **`Constraint constraints/compute.trustedImageProjects violated`** from
  Terraform: your organisation only allows images from approved projects.
  Ask your Google Cloud administrators to allow `paloaltonetworksgcp-public`.

## Problem: `Constraint constraints/compute.vmExternalIpAccess violated`

Your organisation forbids public IPs on virtual machines. The firewalls need
them: on their management interfaces (for your access, licensing and
updates) and on the branch's untrust interface (the tunnel endpoint). Ask
your administrators for an exception for this project.

## Problem: `panos_auth_codes is not set`

`deploy.sh` will not build BYOL firewalls without a license code, because they
would boot but never pass traffic. Add it as described in
[3.1](#31--license-codes).

## Problem: `There is a peering operation in progress`, `There is a route operation in progress` (or another transient API error)

Google Cloud allows only one peering change at a time on a network, and some
operations briefly report a resource as "not ready". The code orders the
peerings to avoid this, but if you hit it, simply re-run `./deploy.sh`;
Terraform carries on from where it stopped.

## Problem: timed out waiting for the management API

The firewalls were still booting. Resume:

```bash
python3 scripts/configure.py
```

If it times out again, check the virtual machines are running:

```bash
gcloud compute instances list --filter='labels.project=panw-ha' \
  --format='table(name,zone.basename(),status)'
```

All should be `RUNNING`. Then read a firewall's boot log, which needs no
login (use `panw-ha-branch-fw` for the branch):

```bash
gcloud compute instances get-serial-port-output panw-ha-fw-a --zone us-central1-a \
  | grep -iE 'bootstrap|licen|CRITICAL|error' | tail -30
```

If the firewall reached a login prompt and the web page loads but every
login is refused, bootstrap did not apply: see "every login is rejected"
below. If the API never answers at all, you probably can't reach it: see the
next problem.

## Problem: can't reach the firewall web pages

The page times out (no certificate warning, nothing). Common causes:

1. **Your public IP isn't allowed.** Your IP changed, or you're behind a
   proxy that uses a different IP per destination. Check the VPC firewall
   rules on the management networks:
   ```bash
   gcloud compute firewall-rules list --filter='network~panw-ha-(branch-)?mgmt' \
     --format='table(name,network.basename(),sourceRanges.list(),allowed[].map().firewall_rule().list())'
   ```
   Fix it by setting `mgmt_allowed_cidrs` (or `admin_workstation_cidrs`) in
   `terraform.tfvars` and running `terraform apply`.
2. **The firewall's own permitted-IP list** doesn't include your IP. It is
   written at first boot, so changing the Terraform settings doesn't update
   it (unless you use `0.0.0.0/0`, which builds the firewall without a
   list). Add your address on each firewall through the serial console
   (below):
   ```
   configure
   set deviceconfig system permitted-ip 203.0.113.45/32
   commit
   exit
   ```
3. **Automatic remediation** in your organisation deleted or narrowed a
   management rule. `terraform plan` shows it wanting to put the rule back.
   Check with your security team before re-applying it.

**The way in that always works: the serial console.** It goes through
Google's API over HTTPS, needs no firewall rules, and passes most corporate
proxies:

```bash
gcloud compute connect-to-serial-port panw-ha-fw-a --zone us-central1-a
```

Log in as `pandmin`; type `~.` at the start of a line to leave. It gives you
the PAN-OS command line (not the web page), which is enough to fix the
permitted-IP list or check HA (`show high-availability state`). If it is
refused with `serial port access is disabled`, your organisation has set
the `compute.disableSerialPortAccess` policy; ask your administrators.

`configure.py` talks to the firewalls' public management IPs, so to run it
again you need direct access back.

## Problem: SSH hangs at `kex_exchange_identification` or `banner exchange`

The TCP connection opens but SSH never starts: your network (often a
corporate proxy) blocks outbound SSH. Use the web UI, or the serial console
above.

## Problem: every login is rejected (`Invalid Credential`)

The login page loads, but `pandmin` and the password from
`.secrets/admin_password` are refused, and `configure.py` reports
`403 Invalid Credential`. Work out which cause it is:

0. **Bootstrap never applied (check this first).** Reboot one firewall and
   read the login prompt it prints on the serial console:
   ```bash
   gcloud compute instances reset panw-ha-branch-fw --zone us-central1-a
   # wait ~3 minutes, then:
   gcloud compute instances get-serial-port-output panw-ha-branch-fw --zone us-central1-a \
     | grep ' login:' | tail -1
   ```
   `panw-ha-branch-fw login:` means the configuration loaded. **`PA-VM
   login:`** (the factory hostname) means it did not: the firewall booted
   on factory settings, so `pandmin` doesn't exist. On this project's first
   deploy that happened to all three firewalls, licensed or not, because
   their service accounts had only log and metric roles. VM-Series needs the
   read-only project roles in `service_accounts.tf` to bootstrap. Run
   `terraform apply` to restore them, then rebuild the firewalls (below).
   The first boot always prints `vm login:`, so only a **second** boot's
   prompt tells you anything.
1. **Try SSH as `admin` with the key.** If that works, log in and run
   `show system bootstrap status` and `show system info`.
2. **The firewall isn't licensed.** Without a license PAN-OS never finishes
   starting its authentication service, so no password works. Read the boot
   log from Google Cloud, which needs no login (use `panw-ha-branch-fw` for
   the branch):
   ```bash
   gcloud compute instances get-serial-port-output panw-ha-fw-a --zone us-central1-a \
     | grep -iE 'licen|CRITICAL'
   ```
   `… is not supported for this platform` means the auth code is for the
   wrong product (you need a VM-Series capacity code). A size mismatch means
   the machine is smaller than the licensed model. If only the **branch**
   fails while the pair is fine, the shared code has probably run out of
   seats: set `branch_auth_codes`. Fix the code in `terraform.tfvars` and
   rebuild the firewall (below).
3. **The password hash format.** PAN-OS accepts `$5$` (SHA-256) hashes; this
   project generates those. A `$6$` hash loads without error but rejects
   every login. Only relevant if you've changed `scripts/phash_helper.py`.

Licensing and the admin password are applied only at a firewall's **first**
boot. To rebuild just the firewalls (keeping the networks, reserved IPs,
load balancers and test servers):

```bash
terraform apply -replace='google_compute_instance.fw["a"]' -replace='google_compute_instance.fw["b"]'   # main site
terraform apply -replace='google_compute_instance.branch_fw[0]'                                          # branch
python3 scripts/configure.py
```

That takes about 20 minutes. `configure.py` puts the tunnel, the inbound
rule and the threat updates back. Rebuilt firewalls don't release their old
licenses: deactivate the old serial numbers in the Palo Alto support portal,
or the auth code may run out of seats.

## Problem: a commit fails with "Validation Error … unexpected here" or "no UUID found for rule"

The firewall loaded a configuration at boot that it then refuses to commit,
so **every** later commit fails. Known causes, all fixed in the current
templates: `passive-link-state` under active-passive, `action` under
`ha2-keep-alive`, and rules without a `uuid`. If you've edited
`templates/bootstrap.xml.tftpl` or `templates/branch-bootstrap.xml.tftpl`,
run the firewall's own check on the **Commit** menu (**Validate Commit**) to
see the offending lines. A copy of exactly what each firewall was given is
in `.rendered/`.

## Problem: both firewalls say "Active" (split brain)

The HA1 heartbeat isn't getting through. This is worse in this design than
it sounds: both firewalls then answer the health checks, so the load
balancers spread traffic across both, and connections break at random.

1. On both: **Device → High Availability → Link and Path Monitoring**: is HA1
   up?
2. The VPC firewall rule `panw-ha-mgmt-ha1` must allow TCP 28769, TCP 28260
   and ICMP from `10.100.0.0/24`, and `panw-ha-ha2` UDP 29281 from
   `10.100.1.0/24`:
   ```bash
   gcloud compute firewall-rules describe panw-ha-mgmt-ha1 --format='yaml(sourceRanges,allowed)'
   gcloud compute firewall-rules describe panw-ha-ha2 --format='yaml(sourceRanges,allowed)'
   ```
   If either is missing or changed, `terraform apply` restores it.
3. Re-run `python3 scripts/configure.py --verify-only`.

To recover: suspend one firewall, let the other settle as the only active,
then make the suspended one functional again.

## Problem: HA fails over but the load balancers don't follow

Or, the same root cause: **both firewalls show `UNHEALTHY`** on a load
balancer, and nothing gets through. The health checks are TCP 443 to the
load balancer's own address on the firewall (`loopback.1` = floating IP,
`loopback.2` = `10.100.3.100`). Check, in order:

1. **On the firewalls** (both, since the passive one must be ready too):
   - **Network → Interfaces → Loopback:** `loopback.1` has the floating IP,
     `loopback.2` has `10.100.3.100`, and both use Interface Mgmt profile
     `lb-health`.
   - **Network → Network Profiles → Interface Mgmt → lb-health:** HTTPS
     ticked, and Permitted IP Addresses include `35.191.0.0/16`,
     `130.211.0.0/22`, `209.85.152.0/22` and `209.85.204.0/22`.
   - **Policies → Security:** `allow-health-checks` exists and sits above
     `deny-all`. In **Monitor → Traffic**, filter with
     `( addr.src in 35.191.0.0/16 )`; hits on `deny-all` mean that rule is
     missing or below it.
   - **Network → Virtual Routers → trust → Static Routes:** routes
     `health-check-1` and `health-check-2` send `35.191.0.0/16` and
     `130.211.0.0/22` out of `ethernet1/2` via `10.100.3.1`.
2. **In Google Cloud:** the VPC firewall rules `panw-ha-trust-health-checks`
   (TCP 443 from `35.191.0.0/16` and `130.211.0.0/22`) and
   `panw-ha-untrust-all` exist:
   ```bash
   gcloud compute firewall-rules list --filter='name~panw-ha-(trust-health|untrust-all)'
   ```
3. **Health check logs.** Logging is on for both health checks; each change
   of state is recorded:
   ```bash
   gcloud logging read 'logName:"compute.googleapis.com%2Fhealthchecks"' \
     --freshness 1h --limit 20 --format json | grep -E 'healthState|probeResultText|instance'
   ```

Re-running `python3 scripts/configure.py` doesn't change any of these; they
come from the bootstrap and from Terraform. If one was edited on a firewall,
put it back by hand or rebuild that firewall.

## Problem: the load balancers follow, but traffic stops after a failover

1. `--verify-only` → **Firewall next hops**: any `[FAIL] … is not on its own
   … subnet` means a static route on that firewall points at a gateway it
   can't reach. Fix it in **Network → Virtual Routers** (`default` route
   `default` via `10.100.2.1` on `ethernet1/1`; `trust` routes via
   `10.100.3.1` on `ethernet1/2`) and commit.
2. The inbound rule and policy are copied to the passive firewall only by
   `configure.py`. If you changed policy on the active firewall and didn't
   run `--sync-config`, the new active one doesn't have it. Make sure
   **Device → High Availability → General → Setup → Enable Config Sync** is
   **off** on both, then run `python3 scripts/configure.py --sync-config`.

## Problem: the web page doesn't answer

1. `python3 scripts/configure.py --verify-only`: is a firewall active, and
   is it the only `HEALTHY` one on both load balancers? If the
   "Load balancer health" step says **`no backends`**, the firewalls have
   dropped out of their instance groups. Check with
   `gcloud compute instance-groups unmanaged list-instances panw-ha-fw-a-ig --zone us-central1-a`;
   `terraform apply` puts them back.
2. Re-run `python3 scripts/configure.py`; it re-creates the inbound rules if
   they're missing.
3. Is the web server running? Check over IAP:
   ```bash
   gcloud compute ssh panw-ha-workload-a --zone us-central1-a --tunnel-through-iap \
     --command 'systemctl status web-test --no-pager; curl -s http://127.0.0.1/ip'
   ```
   To reinstall it on a running server (it is the server's startup script):
   ```bash
   gcloud compute ssh panw-ha-workload-a --zone us-central1-a --tunnel-through-iap \
     --command 'sudo google_metadata_script_runner startup'
   ```
4. On the active firewall, **Monitor → Traffic**, filter on port 80. Hits on
   `deny-all` mean policy is blocking it.

## Problem: a test server can't reach the internet

1. `--verify-only`: active firewall, correct next hops, load balancers
   healthy on the active firewall?
2. **Monitor → Traffic** on the firewall in front of it (the active firewall
   at the main site, or the branch firewall), filtered on the server's IP.
3. Check the server actually has the default route via the internal load
   balancer, learned over peering:
   ```bash
   gcloud compute routes list --filter='network~panw-ha-trust' \
     --format='table(name,destRange,nextHopIlb.basename(),priority)'
   gcloud compute networks peerings list --network panw-ha-spoke-a
   ```
   You should see `panw-ha-trust-default-via-fw` (`0.0.0.0/0`, priority
   100) and a peering in state `ACTIVE` with custom routes imported. At the
   branch, the route is `panw-ha-branch-default-via-fw` (next hop
   `10.200.2.10`), applied only to the branch test server by its network
   tag.

## Problem: IAP SSH to a test server fails

This also shows up as `[warn] Could not run the end-to-end check over IAP
SSH` in `configure.py`. Match the error:

| Error | Cause and fix |
|---|---|
| `Error while connecting [4033: 'not authorized']` | You lack the IAP-secured Tunnel User role |
| `Error while connecting [4003: 'failed to connect to backend']` | The server isn't running yet, or the VPC firewall rule allowing SSH from IAP (`35.235.240.0/20`) is missing. Rules: `panw-ha-spoke-a-iap-ssh`, `panw-ha-spoke-b-iap-ssh`, `panw-ha-branch-iap-ssh`; `terraform apply` restores them |
| `Permission denied (publickey)` | OS Login refused you: you lack an OS Login role, or the Service Account User role on the test servers' service account |
| `Required 'compute.instances.get' permission` | Wrong project, or no Compute access at all |

Grant the roles (replace the email; a project owner can run this):

```bash
ME=you@example.com
for ROLE in roles/iap.tunnelResourceAccessor roles/compute.osAdminLogin roles/iam.serviceAccountUser; do
  gcloud projects add-iam-policy-binding YOUR-PROJECT-ID --member="user:$ME" --role="$ROLE" --condition=None
done
```

Role changes can take a minute or two to apply. If your organisation
requires two-step verification for OS Login, `gcloud` prompts for it.

## Problem: the IPsec tunnel does not come up

1. `python3 scripts/configure.py --verify-only` starts negotiation and
   reports the result.
2. On the branch firewall, go to **Monitor → System** and filter with
   `( subtype eq vpn )`. A message about the IKE ID or the pre-shared key
   means the two ends disagree. Re-run `python3 scripts/configure.py` to
   reapply both ends. (The branch sits behind Google Cloud's one-to-one
   address translation, so it identifies itself by its **public** untrust
   IP; the pair uses the floating IP, from `loopback.1`.)
3. Check that the main site has an active firewall and that it is the
   only `HEALTHY` one on the external load balancer (`--verify-only`). The
   branch connects only to the floating IP.
4. The branch's VPC firewall rule `panw-ha-branch-untrust-peer` admits only
   the floating IP. If the floating IP ever changed (for example after a
   rebuild), `terraform apply` updates the rule.
5. On both ends, **Monitor → Traffic** filtered on `( port.dst eq 500 )`.
   Hits on `deny-all` (app `not-applicable`) mean `allow-ike` is missing or
   below `deny-all`. The branch's own IKE packets leave from its private
   untrust address (`10.200.1.x`), so the rule must list that subnet too.
   Re-run `python3 scripts/configure.py`.
6. **A commit error during the tunnel step** that mentions `pq-kem`,
   `pq-ppk`, `ake` or `ml-kem`: the firewall's PAN-OS is too old for the
   quantum-safe settings. Check `show system info` for 12.2.3 or later.
7. **`--verify-only` says the tunnel is up but not quantum-safe** (for
   example `no post-quantum pre-shared key`): the SA was negotiated without
   the post-quantum parts. Both ends must have the same PPK, which comes
   from `.secrets/ipsec_ppk`. Re-run `python3 scripts/configure.py` to
   reapply both ends, then compare with `show vpn ike-sa gateway hub-gw` on
   the branch.

## Problem: the tunnel is up but test servers can't reach each other

1. **Monitor → Traffic** on both ends, filtered on the other site's network
   (`( addr in 10.200.0.0/16 )` at the main site, `( addr in 10.100.0.0/16 )`
   at the branch). Hits on `deny-all` mean `allow-site-to-site` is missing.
2. Each end needs a static route to the other site's network via `tunnel.1`
   (**Network → Virtual Routers → default → Static Routes**, `to-branch` or
   `to-hub`). Re-run `python3 scripts/configure.py` to restore it.
3. The VPC firewall rules on the inside networks must admit the other site:
   `panw-ha-trust-inside`, `panw-ha-spoke-a-inside` and
   `panw-ha-spoke-b-inside` allow `10.200.0.0/16`; `panw-ha-branch-trust-inside`
   allows `10.100.0.0/16`. `terraform apply` restores them.

## Problem: threat updates fail

1. **License error:** the firewall has no license, or lacks the
   subscription for that update type. If it reuses `panos_auth_codes`, the
   code must cover three firewalls; set `branch_auth_codes` to give it its
   own code.
2. **`check not ready` for several minutes, then a failure:** the firewall
   could not reach Palo Alto's update servers yet, or (seen on the first
   deploy, for Antivirus) the server offered no releases in the minutes
   after licensing. `configure.py` retries both for 10 minutes. Re-run
   `python3 scripts/configure.py`; it skips anything already installed.

## Problem: one firewall has no license (`NO LICENSES INSTALLED`)

`configure.py` warns `NO LICENSES INSTALLED` for one firewall, and its
system log (**Monitor → System**) shows `Failed to install license using
authcode`. When the others licensed with the same code, the code has run
out of seats (each firewall takes one 16-vCPU seat, so the main site plus
the branch need **48 vCPUs**). Free seats by deactivating old serial numbers
in the Palo Alto support portal, or use another code. You don't need to
rebuild the firewall: put the code in `terraform.tfvars` (`panos_auth_codes`,
or `branch_auth_codes` for the branch), then license it in place from its
CLI (SSH as `admin` with `.secrets/panw-ha-key.pem`):

```
request license fetch auth-code <YOUR-AUTH-CODE>
```

Then run `python3 scripts/configure.py` again to install its threat updates
and re-check everything. If it is the passive firewall, traffic is not
affected.

## Problem: Terraform errors about the lock file, checksums or plugins

Errors such as `failed to read dependency lock file`, `the cached package
… does not match any of the checksums` or `Failed to read any lines from
plugin's stdout` usually mean the project sits in a cloud-synced folder
(Google Drive, iCloud Drive, OneDrive, Dropbox). The sync client rewrites
or offloads Terraform's files while it works, and the same can happen to
`terraform.tfstate` mid-deploy, which would leave resources Terraform no
longer tracks. Copy the project to a normal local folder (for example
`~/panw-deploy`), together with `terraform.tfvars`, and run `./deploy.sh`
there. `terraform.tfstate` and `.secrets/` then live in that folder, so run
`./destroy.sh` from it too.

## Problem: `terraform apply` failed partway through

Terraform is safe to re-run; it creates only what's missing:

```bash
./deploy.sh
```

## Problem: `terraform plan` wants to replace the firewalls or test servers

It shouldn't. The firewalls and test servers ignore newer image releases,
and nothing in Google Cloud changes during a failover (only the load
balancers' view of who is healthy), so running `terraform apply` after a
failover finds no drift. If the plan wants to replace an instance, look at
which setting it names: changing things like `machine_type` or the
bootstrap does need a rebuild. If you didn't change anything, you're
probably on an older copy of the code. Don't apply; update the code first.

## Problem: I lost the admin password

```bash
cat .secrets/admin_password
```

If `.secrets/` is gone, the password can't be recovered. SSH in as `admin`
with the key (if you still have `.secrets/panw-ha-key.pem`) and set a new
one, or destroy and redeploy.

## Getting more detail out of any failure

```bash
python3 scripts/configure.py --verify-only   # full health report
terraform output                             # every value the stack produced
./scripts/watch-failover.sh                  # live load-balancer health
gcloud compute instances get-serial-port-output panw-ha-fw-a --zone us-central1-a   # boot log
```

The firewall's own explanation of what it did is under **Monitor → System**
in the web UI.

---

# Part 11 — Delete everything

**Do this when you're finished;** the whole build costs roughly $60 per day.

```bash
cd ~/Downloads/panw-ha-gcp
./destroy.sh
```

It lists what will be deleted (both sites) and asks you to type `destroy`
(not `yes`). It takes about 10 minutes and ends with `Destroy complete!`.
The bootstrap buckets are emptied and deleted along with everything else.

### If it fails with `resource is in use` or `already being used by` on a network

Something outside Terraform added resources to one of the VPC networks, and
Google Cloud won't delete a network that still has firewall rules, VMs or
other resources in it. The usual culprit is a VPC firewall rule created by
hand or by automatic remediation. This lists every firewall rule on the
project's `panw-ha-` networks:

```bash
gcloud compute firewall-rules list --filter='network~/panw-ha-' \
  --format='table(name,network.basename())'
```

Terraform's own rules are `panw-ha-mgmt-admin`, `-mgmt-admin-workstation`,
`-mgmt-ha1`, `-ha2`, `-untrust-all`, `-trust-inside`,
`-trust-health-checks`, `-spoke-a-inside`, `-spoke-b-inside`,
`-spoke-a-iap-ssh` and `-spoke-b-iap-ssh` at the main site, and
`panw-ha-branch-mgmt-admin`, `-branch-mgmt-admin-workstation`,
`-branch-untrust-peer`, `-branch-trust-inside` and `-branch-iap-ssh` at the
branch. Delete any other one listed:

```bash
gcloud compute firewall-rules delete <rule name>
```

then run `./destroy.sh` again.

### Confirm nothing is left

```bash
gcloud compute instances list --filter='labels.project=panw-ha'
gcloud compute addresses list --filter='name~^panw-ha'
gcloud compute networks list --filter='name~^panw-ha'
gcloud storage ls | grep panw-ha
```

**Empty output from all four (`Listed 0 items.` is fine) means you're
clean.** Reserved static IPs are billed even when nothing uses them, so make
sure the addresses list is empty.

### Licenses

Destroying the firewalls doesn't release their BYOL licenses. Deactivate
all three serial numbers in the Palo Alto support portal so the auth codes
can be used again.

### What stays on your Mac

`.secrets/` (password, SSH key, IPsec pre-shared key and post-quantum
pre-shared key). Delete it when
you're sure you're done: `rm -rf .secrets`

---

# Quick reference

```bash
cd ~/Downloads/panw-ha-gcp
gcloud auth login                                # if gcloud's login expired
gcloud auth application-default login            # if Terraform's login expired

./deploy.sh --plan-only                          # preview, change nothing
./deploy.sh                                      # deploy everything (asks first)

python3 scripts/configure.py                     # configure + verify (safe to re-run)
python3 scripts/configure.py --verify-only       # health check, pair + load balancers + tunnel
python3 scripts/configure.py --failover-test     # fail over (run again to fail back)
python3 scripts/configure.py --sync-config       # copy policy active -> passive
./scripts/watch-failover.sh                      # live load-balancer health (2nd window)

terraform output floating_service_ip             # http://<this>/ = test web page
terraform output firewall_management_urls        # main-site firewall web UIs
terraform output branch_firewall_management_url  # branch firewall web UI
terraform output workload_instances              # main-site test servers and their zones
terraform output branch_workload_private_ip      # branch test server (reach it over the tunnel)
cat .secrets/admin_password                      # pandmin password (all three firewalls)
cat .secrets/ipsec_psk                           # IPsec pre-shared key
cat .secrets/ipsec_ppk                           # post-quantum pre-shared key (RFC 8784)

gcloud compute ssh panw-ha-workload-a --zone us-central1-a --tunnel-through-iap        # shell on test server A
gcloud compute ssh panw-ha-workload-b --zone us-central1-b --tunnel-through-iap        # shell on test server B
gcloud compute ssh panw-ha-branch-workload --zone us-central1-a --tunnel-through-iap   # shell on the branch test server
gcloud compute connect-to-serial-port panw-ha-fw-a --zone us-central1-a                # firewall console (break-glass)

./destroy.sh                                     # delete everything
```

**In the PAN-OS web interface:**

| Task | Where |
|---|---|
| HA status (main site) | Dashboard → High Availability widget |
| Suspend / restore a firewall | Device → High Availability → Operational Commands |
| Load balancer addresses (health check targets) | Network → Interfaces → Loopback |
| Health check access profile (`lb-health`) | Network → Network Profiles → Interface Mgmt |
| IPsec tunnel status | Network → IPSec Tunnels |
| Threat update versions and schedule | Device → Dynamic Updates |
| Licenses | Device → Licenses |
| Static routes / next hops | Network → Virtual Routers → default / trust → Static Routes |
| Traffic logs | Monitor → Traffic |
| System logs (including IKE) | Monitor → System |

---

# A successful run, in short

All of these are true:

1. ✅ `--verify-only` is all `[ ok ]`: one active, one passive, correct next
   hops, only the active firewall `HEALTHY` on both load balancers, web page
   answering, tunnel up.
2. ✅ `http://<floating IP>/` shows a test server's IP.
3. ✅ A main-site test server reaches the internet from the floating IP,
   reaches the other test server through the firewall (7.3), and fetches the
   branch test server's page across the tunnel (7.4); every firewall's
   **Device → Dynamic Updates** shows current threat content.
4. ✅ `--failover-test` reports `Both load balancers moved off …` within
   seconds (note the time it prints).
5. ✅ It reports `After: … -> <same IP>`: the web page came back through the
   other firewall.
6. ✅ After the failover, the tunnel is up on the new active firewall and
   carries traffic between the sites.
7. ✅ Running it again fails back the other way.

Points 4 to 6 are what distinguish a working HA pair in Google Cloud from two
firewalls that merely agree about who is in charge: the public address, the
test servers' next hop and the branch tunnel all follow the active firewall.
