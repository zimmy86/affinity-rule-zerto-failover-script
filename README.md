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

The script is **idempotent**: existing groups and rules are reused rather than
duplicated, and only members not already present are added, so it is safe to run
repeatedly (re-failover, re-move, or re-test).

## Operation behavior

Behavior is driven by `$env:ZertoOperation`:

| Operation              | Zerto action   | Behavior                                                        |
| ---------------------- | -------------- | -------------------------------------------------------------- |
| `FailoverBeforeCommit` | Failover Live  | Runs; creates the rule and updates group membership.          |
| `MoveBeforeCommit`     | Move           | Runs; creates the rule and updates group membership.          |
| `Test`                 | Failover Test  | Runs, but appends `" - testing recovery"` to each VM name to target the test VMs. |
| *Any other value*      | —              | **No action**; exits cleanly (`0`) before connecting. Covers failover rollback, move rollback, test teardown, and any empty or unrecognized value. |

This strict allowlist guarantees the rule logic never runs during a rollback, even
though a post-recovery script also fires in that case.

## Requirements

- **PowerShell Core** — installed on the Linux-based ZVM Appliance by default.
- **VMware PowerCLI** — available on the appliance. Validated against
  `VMware.VimAutomation.Core` **13.3.0**. The empty-VM-group populate path is written to
  work on any PowerCLI version: it uses the raw vSphere API rather than relying on
  `Set-DrsClusterGroup -Add`, which could not populate a previously-empty group before
  PowerCLI 12.1.0.
- **DRS enabled** on the recovery cluster (VM-to-Host rules require DRS).
- All hosts listed for a site must belong to the **same DRS cluster**.

## Configuration

Edit the `CONFIGURATION` section near the top of
[`affinity_rule_zerto_post_script.ps1`](affinity_rule_zerto_post_script.ps1):

- **`$sites`**: one entry per vCenter/site, each configured independently with its own
  values:
  - `Name`: friendly label used only in logging.
  - `VCenterIP`: must exactly match the value Zerto reports in
    `$env:ZertoHypervisorManagerIP` for that site.
  - `VCUser` / `VCPw`: the vCenter account and password used to create the DRS objects.
  - `Hosts`: the ESXi host(s) the VM(s) must run on at this site, listed one per line and
    extendable as needed. All hosts for a site must be in the same DRS cluster.
- **`$baseVmNames`**: a single shared list of VM(s) to pin. The same names apply to both
  sites because a VM keeps its name across a Move or Failover. List one per line,
  extendable as needed.
- **`$ForceContinueOnError`** — whether an error should fail the recovery (see below).

### DRS object names (optional)

The three DRS objects the script creates use a `Zerto_Created_` prefix by default, so
they are easy to spot in vCenter. These names are optional to change. They are not in the
top `CONFIGURATION` section; they are set together in the **DERIVED NAMES** block in the
script body:

- **`$vmGroupName`** (default `Zerto_Created_VMGroup`) sets the VM DRS group name.
- **`$hostGroupName`** (default `Zerto_Created_HostGroup`) sets the host DRS group name.
- **`$ruleName`** (default `Zerto_Created_MustRunOn`) sets the VM-to-Host rule name.

If you change them, keep these points in mind:

- Use the same names on both site ZVMs, so either direction of a Move or Failover manages
  the same objects.
- The script finds and reuses objects by these exact names. If you rename them after the
  objects already exist under the old names, the next run creates a new set under the new
  names and leaves the old set in place. Remove the old objects in vCenter to avoid
  duplicates.
- Keeping a clear shared prefix (such as `Zerto_Created_`) is recommended so the objects
  stay easy to identify.

> [!WARNING]
> The committed copy is a sanitized template that uses `<site_a_*>` / `<site_b_*>` and
> `<vm_name_*>` placeholders. Fill in your real vCenter IPs, credentials, hosts, and VM
> names **locally** before running, and do not commit real credentials. Consider a
> dedicated least-privilege vCenter service account rather than a full administrator.

## Usage

1. Edit the `CONFIGURATION` section as described above.
2. Upload the script to the **ZVM Appliance Recovery Script repository** and copy its
   path (see the Zerto *Manage Recovery Scripts* screen).
3. In the VPG's **Recovery** tab, paste the path into the **Post-Recovery Script**
   field. Deploy the same script to both sites' ZVMs.
4. Output is written **directly** to `affinity_rule_post_script_log.txt` in
   `$env:ZertoOutputDir`, the only writable location on the appliance. There is **no**
   writability probe and **no** fallback (not `$env:ZertoWorkingDir`, the script folder,
   or the system temp directory). Off-appliance manual runs are unsupported: when
   `$env:ZertoOutputDir` is unset, `$OutputFile` is `$null` and the first `Write-Log` call
   throws on `Out-File -FilePath $null`, so the script errors out rather than skipping
   logging. Set `$env:ZertoOutputDir` to a writable path first if running manually. Run
   with `-Verbose` for a detailed trace.

## Error handling & exit codes

| Exit code | Meaning                                                        |
| --------- | ------------------------------------------------------------- |
| `0`       | Success, or a no-action operation (e.g. rollback).            |
| `1`       | An error occurred and force-continue was not enabled.         |

On error, behavior is governed by `$ForceContinueOnError` combined with Zerto's
`$env:ZertoForce`: if **either** indicates force, the script logs the error but exits
`0` so the recovery operation continues.

## Logging

`INFO`, `WARN`, and `ERROR` lines are written to the log file; `VERBOSE` lines (to both
file and screen) are written only when `-Verbose` is supplied. The appliance runs the
script headless, so the **log file is the source of truth**. Each `Write-Log` line is a
plain `Out-File -Append` to `$env:ZertoOutputDir` (confirmed writable on the appliance,
so it is not guarded and can throw on a bad path). The one exception is the `catch`
block, which writes the exception diagnostics through a single guarded append so that a
logging failure there cannot mask the real error before the force evaluation runs.

If an existing affinity rule is found to have drifted from the intended state (disabled,
or pointing at a different VM/host group or rule type), the rule is **left in place** and
a `WARN` is logged — the script does not auto-reconcile it.

## Version history

**1.1**
- **F1** — Idempotent group membership adds: only members not already in a group are
  passed to `-Add`.
- **F2** — Async-safe, version-independent empty-VM-group create/populate via the raw
  vSphere API (waits for the reconfigure task to commit before the rule is created).
- **F3** — Best-effort success-path `Disconnect-VIServer`, so a cleanup error can no
  longer flip a successful run into a reported failure.
- **F4** — VM inventory fetched once instead of once per configured VM name.
- **F5** — `WARN` on existing-rule drift (disabled / wrong groups / wrong type); no
  auto-reconcile.
- **F6** — Test-mode VM name list is always an array.
- **F7** — The write-access probe and directory fallbacks were **removed**: the
  `New-Item`/`Remove-Item` probe gives a false negative on the appliance (it fails in the
  output directory even though `Out-File -Append` there succeeds). The log is now written
  directly to `$env:ZertoOutputDir`, with no probe and no
  `$env:ZertoWorkingDir`/script-folder/temp fallback.

See the `SCRIPT VERSION AND CHANGE LOG` block at the top of the script for full detail.

**1.0** — Initial version.

## Disclaimer

Provided as-is, without warranty. Test thoroughly in a non-production environment
before relying on it during a real failover. Not an official Zerto or Broadcom/VMware
product.
