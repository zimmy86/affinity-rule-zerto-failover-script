# Zerto Post-Recovery Script: Create VM-to-Host Affinity Rule

A [Zerto](https://www.zerto.com/) post-recovery PowerShell script that pins protected
VMs to chosen ESXi hosts at the recovery site by creating vSphere DRS **VM-to-Host
affinity rules**. After a failover or move, it makes sure the recovered VMs run only on
the hosts you choose.

## What It Does

Each site has one or more **rule sets**. A rule set is a named list of VMs plus the list
of hosts those VMs must run on. Rule sets can be in different DRS clusters or in the
same cluster.

On each run, for each rule set, the script creates (or reuses) three vSphere DRS objects
in the cluster that holds the rule set's hosts:

1. A **host DRS group** containing the rule set's host(s).
2. A **VM DRS group** containing the rule set's VM(s).
3. A **`MustRunOn` VM-to-Host rule** binding the VM group to the host group, confining
   the VMs to that set of hosts (and no hosts outside it).

The object names include the rule set name and a `Zerto_Created_` prefix, so they are
easy to identify (see [DRS Object Names](#drs-object-names-optional)).

If one rule set fails, the script logs the error and goes on with the next rule set. At
the end, it reports the run as failed (see
[Error Handling and Exit Codes](#error-handling-and-exit-codes)).

To make a rule *preferential* (allow other hosts when the preferred ones are
unavailable) instead of *required*, change the rule `-Type` from `MustRunOn` to
`ShouldRunOn` in Step 3 of the script.

## Bidirectional, Single-File Design

The **same file** is deployed to **both** ZVMs. At run time it detects which site it
is recovering *into* (by matching `$env:ZertoHypervisorManagerIP` against each
configured site's `VCenterIP`) and applies that site's vCenter, credentials, and
rule sets automatically. This supports moving workloads from Site A to Site B and, later,
back again, without maintaining two separate scripts.

The script is **idempotent**: existing groups and rules are reused rather than
duplicated, and only members not already present are added, so it is safe to run
repeatedly (re-failover, re-move, or re-test).

## Operation Behavior

Behavior is driven by `$env:ZertoOperation`:

| Operation              | Zerto action   | Behavior                                                        |
| ---------------------- | -------------- | -------------------------------------------------------------- |
| `FailoverBeforeCommit` | Failover Live  | Runs; creates the rules and updates group membership.         |
| `MoveBeforeCommit`     | Move           | Runs; creates the rules and updates group membership.         |
| `Test`                 | Failover Test  | Runs, but appends `" - testing recovery"` to each VM name in every rule set to target the test VMs. |
| *Any other value*      | None           | **No action**; exits cleanly (`0`) before connecting. Covers failover rollback, move rollback, test teardown, and any empty or unrecognized value. |

This strict allowlist guarantees the rule logic never runs during a rollback, even
though a post-recovery script also fires in that case.

## Requirements

- **PowerShell Core**: installed on the Linux-based ZVM Appliance by default.
- **VMware PowerCLI**: available on the appliance. Validated against
  `VMware.VimAutomation.Core` **13.3.0**. The empty-VM-group populate path is written to
  work on any PowerCLI version: it uses the raw vSphere API rather than relying on
  `Set-DrsClusterGroup -Add`, which could not populate a previously-empty group before
  PowerCLI 12.1.0.
- **DRS enabled** on each cluster that holds a rule set's hosts (VM-to-Host rules
  require DRS).
- All hosts in one rule set must belong to the **same DRS cluster**. This is a vSphere
  limit. Different rule sets may use different clusters.

## Configuration

Edit the `CONFIGURATION` section near the top of
[`affinity_rule_zerto_post_script.ps1`](affinity_rule_zerto_post_script.ps1):

- **`$sites`**: one entry per vCenter/site, each configured independently with its own
  values:
  - `Name`: friendly label used only in logging.
  - `VCenterIP`: must exactly match the value Zerto reports in
    `$env:ZertoHypervisorManagerIP` for that site.
  - `VCUser` / `VCPw`: the vCenter account and password used to create the DRS objects.
  - `Rules`: the site's rule sets, one `@{ ... }` block per rule set. Add more blocks
    as needed.
- **`$namePrefix`**: the prefix for the DRS object names (see below).
- **`$ForceContinueOnError`**: whether an error should fail the recovery (see below).

Each rule set has three fields:

- `Name`: a short label you choose, for example `Prod` or `SQL`. Use only letters,
  digits, dash (`-`), and underscore (`_`). It is part of the DRS object names and
  appears in the log. Each `Name` must be unique within a site (ignoring case).
- `Hosts`: the ESXi host(s) the rule set's VMs must run on. All hosts in one rule set
  must be in the same DRS cluster. Different rule sets may use different clusters, and
  a host may be in more than one rule set. You never type the cluster in; the script
  works it out from the hosts.
- `VMs`: the VM(s) this rule set pins. A VM keeps its name across a Move or Failover,
  so list the same VM names at both sites. A VM can be in only **one** rule set per
  site, because two `MustRunOn` rules on one VM would conflict.

List one value in quotes per line (no commas). This example shows one site with two
rule sets. Site B follows the same layout with its own vCenter, hosts, and rule sets:

```powershell
$sites = @(
    @{
        Name      = "<site_a_name>"
        VCenterIP = "<site_a_vc_ip>"
        VCUser    = "<site_a_vc_username>"
        VCPw      = "<site_a_vc_password>"
        Rules     = @(
            @{
                Name  = "<site_a_rule_01_name>"
                Hosts = @(
                    "<site_a_rule_01_esxi_host_01>"
                    "<site_a_rule_01_esxi_host_02>"
                )
                VMs   = @(
                    "<vm_name_01>"
                    "<vm_name_02>"
                )
            }
            @{
                Name  = "<site_a_rule_02_name>"
                Hosts = @(
                    "<site_a_rule_02_esxi_host_01>"
                )
                VMs   = @(
                    "<vm_name_03>"
                )
            }
        )
    }
    # Site B follows the same layout with its own rule sets.
)
```

### Config Check

Before it loads PowerCLI or connects to vCenter, the script checks the selected site's
rule sets. The run stops with a clear `ERROR` in the log, and nothing is changed in
vCenter, if:

- the site has no rule sets;
- a rule set has no `Name`, no `Hosts`, or no `VMs`;
- a `Name` has characters other than letters, digits, dash, or underscore;
- two rule sets have the same `Name` (ignoring case);
- the same VM is listed in two rule sets (ignoring case).

A host or VM listed twice inside the **same** rule set is not an error. The extra copy
is removed and a `WARN` is logged.

### DRS Object Names (Optional)

Each rule set gets its own three DRS objects. For a rule set with `Name = "Prod"` and
the default prefix, the names are:

- `Zerto_Created_Prod_HostGroup` (host DRS group)
- `Zerto_Created_Prod_VMGroup` (VM DRS group)
- `Zerto_Created_Prod_MustRunOn` (VM-to-Host rule)

The `Zerto_Created_` part comes from **`$namePrefix`** in the `CONFIGURATION` section.
Changing it is optional. If you change it, keep these points in mind:

- Use the same prefix and the same rule set names on both site ZVMs, so either direction
  of a Move or Failover manages the same objects.
- The script finds and reuses objects by their exact names. If you change the prefix or
  rename a rule set after its objects exist, the next run creates a new set under the
  new names and leaves the old set in place. Remove the old objects in vCenter by hand.
- Keeping a clear shared prefix is recommended so the objects stay easy to identify.

> [!WARNING]
> The committed copy is a sanitized template that uses `<site_a_*>` / `<site_b_*>` and
> `<vm_name_*>` placeholders. Fill in your real vCenter IPs, credentials, rule set
> names, hosts, and VM names **locally** before running, and do not commit real
> credentials. The placeholder rule set names fail the config check on purpose. Consider
> a dedicated least-privilege vCenter service account rather than a full administrator.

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

## Upgrading From 1.1

Version 1.2 uses new object names that include the rule set name. It does **not**
migrate, rename, or delete the objects that 1.1 created with the old fixed names. After
you deploy 1.2, remove the old objects by hand in vCenter:

1. Delete the rule `Zerto_Created_MustRunOn` first, because it uses both groups.
2. Then delete the groups `Zerto_Created_VMGroup` and `Zerto_Created_HostGroup`.

Do this on each cluster that has them, at both sites.

When you move your 1.1 settings to 1.2, the old site `Hosts` list and the old
`$baseVmNames` list become a rule set: give it a `Name`, and copy the hosts into its
`Hosts` list and the VM names into its `VMs` list.

## Error Handling and Exit Codes

| Exit code | Meaning                                                        |
| --------- | ------------------------------------------------------------- |
| `0`       | Success, or a no-action operation (e.g. rollback).            |
| `1`       | An error occurred and force-continue was not enabled. This includes a failed config check and a run where one or more rule sets failed. |

Each rule set runs on its own. If one rule set fails, the error is logged and the
script goes on with the next rule set. After the last rule set, if any failed, the
script raises one summary error.

On error, behavior is governed by `$ForceContinueOnError` combined with Zerto's
`$env:ZertoForce`: if **either** indicates force, the script logs the error but exits
`0` so the recovery operation continues. The force evaluation also runs for errors
before or during the vCenter connection (for example a wrong password). After an
error, the last log lines show the force evaluation and `Exiting 0.` or `Exiting 1.`

## Logging

`INFO`, `WARN`, and `ERROR` lines are written to the log file; `VERBOSE` lines (to both
file and screen) are written only when `-Verbose` is supplied. The appliance runs the
script headless, so the **log file is the source of truth**. Each `Write-Log` line is a
plain `Out-File -Append` to `$env:ZertoOutputDir` (confirmed writable on the appliance,
so it is not guarded and can throw on a bad path). The one exception is the `catch`
block, which writes the exception diagnostics through a single guarded append so that a
logging failure there cannot mask the real error before the force evaluation runs.

Log lines for one rule set start with `[<rule set name>]`. After the last rule set, a
summary block lists one line per rule set with its cluster, hosts, the number of VMs
added this run, the number already in the group, the number skipped (missing,
ambiguous, or in the wrong cluster), and the result. It also shows the total run time,
which you can compare with the VPG script timeout.

A VM that is not in the same cluster as its rule set's hosts is skipped with a `WARN`,
because vCenter would reject it.

If an existing affinity rule is found to have drifted from the intended state (disabled,
or pointing at a different VM/host group or rule type), the rule is **left in place** and
a `WARN` is logged. The script does not auto-reconcile it, and a drift warning does not
fail the rule set.

## Version History

**1.2**
- **F1**: Rule sets. Each site has a `Rules` list in place of its single `Hosts` list,
  and the global `$baseVmNames` list is removed. Each rule set has its own `Name`,
  `Hosts`, and `VMs`, and gets its own host group, VM group, and rule. Rule sets can be
  in different clusters or the same cluster.
- **F2**: New object names `<prefix><rule set name>_HostGroup`, `_VMGroup`, and
  `_MustRunOn`, with the prefix set once in `$namePrefix`. Objects from 1.1 with the
  old fixed names are not touched (see [Upgrading From 1.1](#upgrading-from-11)).
- **F3**: Config check before the PowerCLI import (see [Config Check](#config-check)).
- **F4**: A host or VM listed twice in the same rule set is removed with a `WARN`
  instead of causing an error.
- **F5**: One connection, one host query, and one VM query per run, shared by all rule
  sets. The per-rule-set work is in one function, `Invoke-RuleSet`.
- **F6**: A VM that is not in its rule set's cluster is skipped with a `WARN`. The
  cluster's hosts come from the host list already fetched, with no extra vCenter call.
- **F7**: The DRS write calls (`New-DrsClusterGroup`, `Set-DrsClusterGroup`,
  `New-DrsVMHostRule`) use `-ErrorAction Stop`. In 1.1 a failure in one of these calls
  did not stop the script, so the run could still report success. In 1.2 it marks the
  rule set as failed. This changes 1.1 behavior.
- **F8**: Fixed the idempotent add from 1.1 F1. **It did not work in 1.1**: it compared
  group members (objects) to Id strings, which never match, so every re-run passed all
  hosts and VMs to `-Add` again. It now compares Id strings on both sides. A group that
  reports no members now counts as empty, so the 1.1 F2 empty-group path runs.
- **F9**: Fixed the drift checks from 1.1 F5. **Three of the four checks did not work in
  1.1**: they read properties that `Get-DrsVMHostRule` does not return, so the wrong
  VM group, wrong host group, and wrong rule type warnings could never appear. Only the
  disabled-rule warning worked. The rule-type warning now prints the rule's real type.
  Drift is still a `WARN` only.
- **F10**: Each rule set runs in its own try/catch. If any rule set fails, one summary
  error goes to the existing catch block and force evaluation, which are unchanged.
- **F11**: Summary block at the end of the log, one line per rule set, plus the total
  run time.
- **F12**: The Test operation adds `" - testing recovery"` to each rule set's VM names.
- **F13**: The "Output directory" verbose line now logs `$env:ZertoOutputDir` (it was
  blank in 1.1). `Set-PowerCLIConfiguration` now sets `-DefaultVIServerMode Single` so
  the "multiple default servers" prompt cannot hang a run.
- **F14**: Fixed the exit code after an error. **This did not work in 1.1 for any error
  before or during the vCenter connection** (no matching site, a PowerCLI import
  failure, or a failed connect such as a wrong password). The catch block's cleanup
  `Disconnect-VIServer` threw a new error when no session was open, so the script ended
  before the force evaluation: the force settings were ignored, `Exiting 1.` was never
  logged, and Zerto could see success. In 1.2 the same problem would also have hit
  every config check failure and every run with a failed rule set. The cleanup line,
  and the success-path disconnect from 1.1 F3, are now wrapped in try/catch. The force
  logic is unchanged.

**1.1**
- **F1**: Idempotent group membership adds: only members not already in a group are
  passed to `-Add`.
- **F2**: Async-safe, version-independent empty-VM-group create/populate via the raw
  vSphere API (waits for the reconfigure task to commit before the rule is created).
- **F3**: Best-effort success-path `Disconnect-VIServer`, so a cleanup error can no
  longer flip a successful run into a reported failure.
- **F4**: VM inventory fetched once instead of once per configured VM name.
- **F5**: `WARN` on existing-rule drift (disabled / wrong groups / wrong type); no
  auto-reconcile.
- **F6**: Test-mode VM name list is always an array.
- **F7**: The write-access probe and directory fallbacks were **removed**: the
  `New-Item`/`Remove-Item` probe gives a false negative on the appliance (it fails in the
  output directory even though `Out-File -Append` there succeeds). The log is now written
  directly to `$env:ZertoOutputDir`, with no probe and no
  `$env:ZertoWorkingDir`/script-folder/temp fallback.

See the `SCRIPT VERSION AND CHANGE LOG` block at the top of the script for full detail.

**1.0**: Initial version.

## Disclaimer

Provided as-is, without warranty. Test thoroughly in a non-production environment
before relying on it during a real failover. Not an official Zerto or Broadcom/VMware
product.
