# Zerto Post-Recovery Script: Create VM-to-Host Affinity Rule

A [Zerto](https://www.zerto.com/) post-recovery PowerShell script that pins one or
more protected VMs to a specific set of ESXi hosts at the recovery site by creating
a vSphere DRS **VM-to-Host affinity rule**. After a failover or move, it ensures the
recovered VMs run only on the hosts you designate.

## What it does

On each run, the script creates (or reuses) three vSphere DRS objects in the recovery
cluster:

1. A **host DRS group** containing the designated host(s).
2. A **VM DRS group** containing the protected VM(s).
3. A **`MustRunOn` VM-to-Host rule** binding the VM group to the host group, confining
   the VMs to that set of hosts (and no hosts outside it).

All three carry a `Zerto_Created_` name prefix so they are easy to identify.

To make a rule *preferential* (allow other hosts when the preferred ones are
unavailable) instead of *required*, change the rule `-Type` from `MustRunOn` to
`ShouldRunOn` in Step 3 of the script.

## Bidirectional, single-file design

The **same file** is deployed to **both** ZVMs. At run time it detects which site it
is recovering *into* — by matching `$env:ZertoHypervisorManagerIP` against each
configured site's `VCenterIP` — and applies that site's vCenter, credentials, and
hosts automatically. This supports moving workloads from Site A to Site B and, later,
back again, without maintaining two separate scripts.

The script is **idempotent**: existing groups and rules are reused and added to rather
than duplicated, so it is safe to run repeatedly.

## Operation behavior

Behavior is driven by `$env:ZertoOperation`:

| Operation              | Zerto action   | Behavior                                                        |
| ---------------------- | -------------- | -------------------------------------------------------------- |
| `FailoverBeforeCommit` | Failover Live  | Runs and creates/updates the rule.                            |
| `MoveBeforeCommit`     | Move           | Runs and creates/updates the rule.                            |
| `Test`                 | Failover Test  | Runs, but appends `" - testing recovery"` to each VM name to target the test VMs. |
| *Any other value*      | —              | **No action**; exits cleanly (`0`) before connecting. Covers failover rollback, move rollback, test teardown, and any empty or unrecognized value. |

This strict allowlist guarantees the rule logic never runs during a rollback, even
though a post-recovery script also fires in that case.

## Requirements

- **PowerShell Core** — installed on the Linux-based ZVM Appliance by default.
- **VMware PowerCLI** — available on the appliance.
- **DRS enabled** on the recovery cluster (VM-to-Host rules require DRS).
- All hosts listed for a site must belong to the **same DRS cluster**.

## Configuration

Edit the `CONFIGURATION` section near the top of
[`affinity_rule_zerto_post_script.ps1`](affinity_rule_zerto_post_script.ps1):

- **`$sites`** — one entry per vCenter/site:
  - `Name` — friendly label used only in logging.
  - `VCenterIP` — **must exactly match** the value Zerto reports in
    `$env:ZertoHypervisorManagerIP` for that site.
  - `VCUser` / `VCPw` — vCenter account used to create the DRS objects.
  - `Hosts` — one or more ESXi hosts the VM(s) must run on at this site (all in the
    same DRS cluster).
- **`$baseVmNames`** — the VM(s) to pin (names are assumed identical at both sites).
- **`$ForceContinueOnError`** — whether an error should fail the recovery (see below).

> [!WARNING]
> The committed copy uses placeholder values (`CHANGE_ME`, `10.0.x.x`). Replace them
> with your real vCenter IPs, credentials, and hosts **locally**, and do not commit
> real credentials. Consider a dedicated least-privilege vCenter service account
> rather than a full administrator.

## Usage

1. Edit the `CONFIGURATION` section as described above.
2. Upload the script to the **ZVM Appliance Recovery Script repository** and copy its
   path (see the Zerto *Manage Recovery Scripts* screen).
3. In the VPG's **Recovery** tab, paste the path into the **Post-Recovery Script**
   field. Deploy the same script to both sites' ZVMs.
4. Output is written to `$env:ZertoOutputDir\affinity_rule_post_script_log.txt`. Run
   with `-Verbose` for a detailed trace when testing manually.

## Error handling & exit codes

| Exit code | Meaning                                                        |
| --------- | ------------------------------------------------------------- |
| `0`       | Success, or a no-action operation (e.g. rollback).            |
| `1`       | An error occurred and force-continue was not enabled.         |

On error, behavior is governed by `$ForceContinueOnError` combined with Zerto's
`$env:ZertoForce`: if **either** indicates force, the script logs the error but exits
`0` so the recovery operation continues.

## Logging

`INFO`, `WARN`, and `ERROR` lines are always written to the log file. `VERBOSE` lines
(to both file and screen) are written only when `-Verbose` is supplied. The appliance
runs the script headless, so the **log file is the source of truth**.

## Disclaimer

Provided as-is, without warranty. Test thoroughly in a non-production environment
before relying on it during a real failover. Not an official Zerto or Broadcom/VMware
product.
