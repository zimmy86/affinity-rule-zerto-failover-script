# Change Log

Changes to `affinity_rule_zerto_post_script.ps1`, newest first.

## 1.2

- **F1** Rule sets. Each site now has a `Rules` list in place of its single `Hosts`
  list, and the global `$baseVmNames` list is removed. Each rule set has its own
  `Name`, `Hosts`, and `VMs`, and gets its own host group, VM group, and rule. Rule
  sets can be in different DRS clusters or in the same cluster. The cluster is still
  worked out from each rule set's hosts.
- **F2** New object names: `<prefix><rule set name>_HostGroup`, `_VMGroup`, and
  `_MustRunOn`. The prefix (`"Zerto_Created_"` by default) is set once in `$namePrefix`
  in the CONFIGURATION section. Objects from 1.1 with the old fixed names
  (`Zerto_Created_VMGroup`, `Zerto_Created_HostGroup`, `Zerto_Created_MustRunOn`) are
  not touched. Remove them by hand.
- **F3** Config check before the PowerCLI import, for the selected site only. The run
  stops with a clear message if the site has no rule sets; a rule set has no Name, no
  Hosts, or no VMs; a Name has characters other than letters, digits, dash, or
  underscore; two rule sets share a Name (ignoring case); or one VM is listed in two
  rule sets (ignoring case, checked on the names before the Test suffix is added).
- **F4** A host or VM listed twice in the same rule set is not an error. The extra copy
  is removed (ignoring case) and a WARN names the rule set and the duplicate.
- **F5** The script connects once and fetches all hosts and all VMs once, then reuses
  both lists for every rule set. The per-rule-set work is in one function,
  `Invoke-RuleSet`. Steps 1 to 3 keep the 1.1 behavior (1.1 F1, F2, and F5, with the
  fixes in F8 and F9 below).
- **F6** New check: a VM that is not in the same cluster as its rule set's hosts gets a
  WARN and is skipped, because vCenter would reject it. The cluster's host list is
  worked out from the host list fetched once, with no extra vCenter call.
- **F7** The write calls inside a rule set (`New-DrsClusterGroup`,
  `Set-DrsClusterGroup`, `New-DrsVMHostRule`) now use `-ErrorAction Stop`. In 1.1 a
  failure in one of these calls was reported by PowerShell but did not stop the script,
  so the run could still report success. In 1.2 such a failure marks the rule set as
  failed. This changes 1.1 behavior.
- **F8** Fixed the idempotent add (1.1 F1). It did not work in 1.1: it compared group
  members (host and VM objects) to Id strings, which never match, so every re-run
  passed all hosts and VMs to `-Add` again. It now compares Id strings on both sides.
  Null members are dropped, so a group that reports no members counts as empty and the
  1.1 F2 empty-group path runs.
- **F9** Fixed the drift checks on an existing rule (1.1 F5). Three of the four checks
  did not work in 1.1: they read `VMGroupName`, `AffineHostGroupName`, and `Mandatory`,
  which `Get-DrsVMHostRule` does not return, so they could never warn. They now read
  `VMGroup.Name`, `VMHostGroup.Name`, and `Type`. The rule-type WARN now prints the
  rule's real type (for example ShouldRunOn or MustNotRunOn) instead of always saying
  ShouldRunOn. The disabled-rule check already worked. Drift is still a WARN only: it
  does not fail the rule set or change the exit code.
- **F10** Each rule set runs in its own try/catch. A failed rule set is logged and
  recorded, and the script goes on with the next one. After the last rule set, if any
  failed, the script throws one summary error, and the existing catch block and force
  evaluation decide the exit code. The force logic is unchanged.
- **F11** Summary block at the end of the log: one line per rule set with its name,
  cluster, hosts, VMs added, VMs already in the group, VMs skipped (missing, ambiguous,
  or in the wrong cluster), and result, plus the total run time.
- **F12** The Test operation adds the `" - testing recovery"` suffix to each rule set's
  VM names. The result stays an array (as in 1.1 F6).
- **F13** Small fixes: the "Output directory" verbose line logged `$OutputPath`, which
  was removed in 1.1 F7, so it printed blank. It now logs `$env:ZertoOutputDir`.
  `Set-PowerCLIConfiguration` now also sets `-DefaultVIServerMode Single` so the
  "multiple default servers" prompt can never hang a non-interactive run.
- **F14** Fixed the exit code after an error. The catch block's cleanup
  `Disconnect-VIServer` threw a new error when no vCenter session was open, because
  `-ErrorAction SilentlyContinue` does not stop that error. The script then ended
  inside the catch block before the force evaluation: the force settings were ignored,
  "Exiting 1" was never logged, and Zerto could see success (exit code 0 in local
  tests). 1.1 had this problem for any error before or during the connection, for
  example no matching site, a PowerCLI import failure, or a failed `Connect-VIServer`
  such as a wrong password. In 1.2 it would also have hit every config check failure
  and every run with a failed rule set, because the success-path disconnect closes the
  session before the summary error. The cleanup line is now wrapped in try/catch
  (best-effort, like 1.1 F3). The success-path disconnect (1.1 F3) throws the same
  error if its session is not found, so it gets the same wrapper. The force logic and
  the guarded log write are unchanged.

## 1.1

- **F1** Host and VM group membership adds are now idempotent: only members not already
  in the group are passed to `-Add`. This hardens re-runs against version-dependent
  behavior where re-adding an existing member can error on some PowerCLI or vCenter
  builds (that behavior is not confirmed across all versions; the filter is safe either
  way).
- **F2** Empty VM-group creation now waits for the asynchronous vSphere reconfigure task
  to commit before the referencing rule is created. When an existing VM group is empty
  and VMs are present, it is populated through the same raw vSphere API path rather
  than `Set-DrsClusterGroup -Add`; `-Add` is used only for groups that already have at
  least one member. This is a precautionary, version-independent guard:
  `Set-DrsClusterGroup -Add` could not populate a previously-empty group before
  PowerCLI 12.1.0. The target appliance runs VMware.VimAutomation.Core 13.3.0 (past that
  fix), so the guard is not strictly required there, only defensive.
- **F3** Success-path `Disconnect-VIServer` is best-effort so a cleanup failure can no
  longer flip a successful run into a reported failure.
- **F4** VM inventory is fetched once instead of once per configured VM name.
- **F5** An existing affinity rule is still left in place, but its enabled state, type,
  and referenced groups are checked and a WARN is logged on drift.
- **F6** The Test-operation VM name projection is wrapped so a single-VM test run stays
  an array.
- **F7** The write-access probe and directory fallbacks were removed: the
  `New-Item`/`Remove-Item` probe gives a false negative on the appliance (it fails in
  the output directory even though `Out-File -Append` there succeeds). The log is now
  written directly to `$env:ZertoOutputDir` with no probe and no
  ZertoWorkingDir/script-folder/temp fallback. Each `Write-Log` line is a plain
  `-Append`; only the catch block keeps one guarded write for the exception
  diagnostics.

## 1.0

- Initial version.
