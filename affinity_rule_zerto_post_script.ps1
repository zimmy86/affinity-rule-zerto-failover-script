# =============================================================================
# ZERTO POST-RECOVERY SCRIPT: CREATE VM-TO-HOST AFFINITY RULE
# =============================================================================
# OVERVIEW
# -----------------------------------------------------------------------------
# This is a Zerto post-recovery script (PowerShell Core) that pins protected VMs
# to chosen ESXi hosts at the recovery site by creating vSphere DRS VM-to-Host
# affinity rules. After a failover or move, it makes sure the recovered VMs run
# only on the hosts you choose.
#
# Each site has one or more RULE SETS. A rule set is a named list of VMs plus
# the list of hosts those VMs must run on. Rule sets can be in different DRS
# clusters or in the same cluster. For each rule set, the script creates three
# vSphere DRS objects in the cluster that holds the rule set's hosts:
#
#   1. A host DRS group containing the rule set's host(s).
#   2. A VM DRS group containing the rule set's VM(s).
#   3. A "MustRunOn" VM-to-Host rule binding the VM group to the host group,
#      confining the VMs to that set of hosts (and no hosts outside it).
#
# The objects are named <prefix><rule set name>_HostGroup, _VMGroup, and
# _MustRunOn. The default prefix is "Zerto_Created_", so a rule set named "Prod"
# gets Zerto_Created_Prod_HostGroup, Zerto_Created_Prod_VMGroup, and
# Zerto_Created_Prod_MustRunOn. This makes them easy to identify.
# The script is built for a two-site, bidirectional setup. The SAME file is
# deployed to BOTH ZVMs; at run time it detects which site it is recovering into
# and applies that site's vCenter, credentials, and rule sets automatically. This
# supports moving workloads from Site A to Site B and, later, back again,
# without maintaining two separate scripts.
# The script is idempotent and safe to run repeatedly: existing groups and rules
# are reused and added to rather than duplicated.
# If one rule set fails, the script logs the error and goes on with the next
# rule set. At the end it reports the run as failed (see SCRIPT EXIT CODES).
#
# HOW TO USE
# -----------------------------------------------------------------------------
# 1. Edit the CONFIGURATION section below:
#      - $sites: one entry per vCenter/site (name, vCenter IP, credentials, and
#        the site's rule sets). The VCenterIP MUST match the value Zerto reports
#        in $env:ZertoHypervisorManagerIP for that site.
#      - Rules (inside each site): one entry per rule set, each with a Name, the
#        Hosts to pin to, and the VMs to pin. A VM can be in only one rule set
#        per site. VM names are assumed identical at both sites.
#      - $namePrefix: the prefix for the DRS object names.
#      - $ForceContinueOnError: whether an error should fail the recovery.
# 2. Upload the script to the ZVM Appliance Recovery Script repository and copy
#    its path (see the Zerto "Manage Recovery Scripts" screen).
# 3. In the VPG's Recovery tab, paste the path into the POST-RECOVERY SCRIPT
#    field. Deploy the same script to both sites' ZVMs.
# 4. Output is written to $env:ZertoOutputDir\affinity_rule_post_script_log.txt.
#    Run with -Verbose for a detailed trace when testing manually.
# REQUIREMENTS
# -----------------------------------------------------------------------------
#   - PowerShell Core - installed on the Linux-based ZVM Appliance by default.
#   - VMware PowerCLI - available on the appliance.
#   - DRS enabled on each cluster that holds a rule set's hosts (VM-to-Host
#     rules require DRS).
#   - All hosts in one rule set must belong to the same DRS cluster. Different
#     rule sets may use different clusters.
# OPERATION BEHAVIOR (driven by $env:ZertoOperation)
# -----------------------------------------------------------------------------
#   FailoverBeforeCommit (Failover Live) - runs; creates the rules, updates group membership.
#   MoveBeforeCommit     (Move)          - runs; creates the rules, updates group membership.
#   Test                 (Failover Test) - runs, but appends " - testing
#                                          recovery" to each VM name in every
#                                          rule set to target the test VMs.
#   Any other value                      - NO ACTION; exits cleanly (0) before
#                                          connecting. This covers failover
#                                          rollback, move rollback, test
#                                          teardown, and any empty or
#                                          unrecognized value, guaranteeing the
#                                          rule logic never runs during rollback.
# SCRIPT EXIT CODES
# -----------------------------------------------------------------------------
#   0 = success, or a no-action operation (e.g. rollback).
#   1 = an error occurred and force-continue was not enabled. This includes a
#       config check failure and a run where one or more rule sets failed.
# On error the behavior is governed by $ForceContinueOnError combined with
# Zerto's $env:ZertoForce (see the CONFIGURATION and catch sections).
# LOGGING
# -----------------------------------------------------------------------------
# INFO, WARN, and ERROR lines go to the log file via a plain Out-File -Append (not
# guarded, so it can throw on a bad path); the catch block keeps one guarded write for
# the exception diagnostics. VERBOSE lines are written (to both file and screen) only
# when -Verbose is supplied. Log lines for one rule set start with [<rule set name>].
# After the last rule set, a summary block lists one line per rule set.
# SCRIPT VERSION AND CHANGE LOG
# -----------------------------------------------------------------------------
# 1.2
#   F1  Rule sets. Each site now has a Rules list in place of its single Hosts
#       list, and the global $baseVmNames list is removed. Each rule set has its
#       own Name, Hosts, and VMs, and gets its own host group, VM group, and
#       rule. Rule sets can be in different DRS clusters or in the same cluster.
#       The cluster is still worked out from each rule set's hosts.
#   F2  New object names: <prefix><rule set name>_HostGroup, _VMGroup, and
#       _MustRunOn. The prefix ("Zerto_Created_" by default) is set once in
#       $namePrefix in the CONFIGURATION section. Objects from 1.1 with the old
#       fixed names (Zerto_Created_VMGroup, Zerto_Created_HostGroup,
#       Zerto_Created_MustRunOn) are not touched. Remove them by hand.
#   F3  Config check before the PowerCLI import, for the selected site only. The
#       run stops with a clear message if the site has no rule sets; a rule set
#       has no Name, no Hosts, or no VMs; a Name has characters other than
#       letters, digits, dash, or underscore; two rule sets share a Name
#       (ignoring case); or one VM is listed in two rule sets (ignoring case,
#       checked on the names before the Test suffix is added).
#   F4  A host or VM listed twice in the same rule set is not an error. The
#       extra copy is removed (ignoring case) and a WARN names the rule set and
#       the duplicate.
#   F5  The script connects once and fetches all hosts and all VMs once, then
#       reuses both lists for every rule set. The per-rule-set work is in one
#       function, Invoke-RuleSet. Steps 1 to 3 keep the 1.1 behavior (1.1 F1,
#       F2, and F5, with the fixes in F8 and F9 below).
#   F6  New check: a VM that is not in the same cluster as its rule set's hosts
#       gets a WARN and is skipped, because vCenter would reject it. The
#       cluster's host list is worked out from the host list fetched once, with
#       no extra vCenter call.
#   F7  The write calls inside a rule set (New-DrsClusterGroup,
#       Set-DrsClusterGroup, New-DrsVMHostRule) now use -ErrorAction Stop. In
#       1.1 a failure in one of these calls was reported by PowerShell but did
#       not stop the script, so the run could still report success. In 1.2 such
#       a failure marks the rule set as failed. This changes 1.1 behavior.
#   F8  Fixed the idempotent add (1.1 F1). It did not work in 1.1: it compared
#       group members (host and VM objects) to Id strings, which never match, so
#       every re-run passed all hosts and VMs to -Add again. It now compares Id
#       strings on both sides. Null members are dropped, so a group that
#       reports no members counts as empty and the 1.1 F2 empty-group path runs.
#   F9  Fixed the drift checks on an existing rule (1.1 F5). Three of the four
#       checks did not work in 1.1: they read VMGroupName, AffineHostGroupName,
#       and Mandatory, which Get-DrsVMHostRule does not return, so they could
#       never warn. They now read VMGroup.Name, VMHostGroup.Name, and Type. The
#       rule-type WARN now prints the rule's real type (for example ShouldRunOn
#       or MustNotRunOn) instead of always saying ShouldRunOn. The
#       disabled-rule check already worked. Drift is still a WARN only: it does
#       not fail the rule set or change the exit code.
#   F10 Each rule set runs in its own try/catch. A failed rule set is logged and
#       recorded, and the script goes on with the next one. After the last rule
#       set, if any failed, the script throws one summary error, and the
#       existing catch block and force evaluation decide the exit code. The
#       force logic is unchanged.
#   F11 Summary block at the end of the log: one line per rule set with its
#       name, cluster, hosts, VMs added, VMs already in the group, VMs skipped
#       (missing, ambiguous, or in the wrong cluster), and result, plus the
#       total run time.
#   F12 The Test operation adds the " - testing recovery" suffix to each rule
#       set's VM names. The result stays an array (as in 1.1 F6).
#   F13 Small fixes: the "Output directory" verbose line logged $OutputPath,
#       which was removed in 1.1 F7, so it printed blank. It now logs
#       $env:ZertoOutputDir. Set-PowerCLIConfiguration now also sets
#       -DefaultVIServerMode Single so the "multiple default servers" prompt
#       can never hang a non-interactive run.
#   F14 Fixed the exit code after an error. The catch block's cleanup
#       Disconnect-VIServer threw a new error when no vCenter session was open,
#       because -ErrorAction SilentlyContinue does not stop that error. The
#       script then ended inside the catch block before the force evaluation:
#       the force settings were ignored, "Exiting 1" was never logged, and Zerto
#       could see success (exit code 0 in local tests). 1.1 had this problem for
#       any error before or during the connection, for example no matching
#       site, a PowerCLI import failure, or a failed Connect-VIServer such as a
#       wrong password. In 1.2 it would also have hit every config check
#       failure and every run with a failed rule set, because the success-path
#       disconnect closes the session before the summary error. The cleanup
#       line is now wrapped in try/catch (best-effort, like 1.1 F3). The
#       success-path disconnect (1.1 F3) throws the same error if its session
#       is not found, so it gets the same wrapper. The force logic and the
#       guarded log write are unchanged.
# 1.1
#   F1  Host and VM group membership adds are now idempotent: only members not
#       already in the group are passed to -Add. This hardens re-runs against
#       version-dependent behavior where re-adding an existing member can error
#       on some PowerCLI or vCenter builds (that behavior is not confirmed across
#       all versions; the filter is safe either way).
#   F2  Empty VM-group creation now waits for the asynchronous vSphere reconfigure
#       task to commit before the referencing rule is created. When an existing
#       VM group is empty and VMs are present, it is populated through the same
#       raw vSphere API path rather than Set-DrsClusterGroup -Add; -Add is used
#       only for groups that already have at least one member. This is a
#       precautionary, version-independent guard: Set-DrsClusterGroup -Add could
#       not populate a previously-empty group before PowerCLI 12.1.0. The target
#       appliance runs VMware.VimAutomation.Core 13.3.0 (past that fix), so the
#       guard is not strictly required there, only defensive.
#   F3  Success-path Disconnect-VIServer is best-effort so a cleanup failure can
#       no longer flip a successful run into a reported failure.
#   F4  VM inventory is fetched once instead of once per configured VM name.
#   F5  An existing affinity rule is still left in place, but its enabled state,
#       type, and referenced groups are checked and a WARN is logged on drift.
#   F6  The Test-operation VM name projection is wrapped so a single-VM test run
#       stays an array.
#   F7  The write-access probe and directory fallbacks were removed: the
#       New-Item/Remove-Item probe gives a false negative on the appliance (it
#       fails in the output directory even though Out-File -Append there succeeds).
#       The log is now written directly to $env:ZertoOutputDir with no probe and no
#       ZertoWorkingDir/script-folder/temp fallback. Each Write-Log line is a plain
#       -Append; only the catch block keeps one guarded write for the exception
#       diagnostics.
# 1.0
#   Initial version.
# =============================================================================

[CmdletBinding()]
param()

# -Verbose handling: when the -Verbose parameter is supplied, PowerShell sets
# $VerbosePreference to "Continue" for this script's scope.
# The Write-Log helper reads that to decide whether to emit VERBOSE lines.


# =============================================================================
#  CONFIGURATION - EDIT THESE VALUES FOR YOUR ENVIRONMENT
# =============================================================================

# --- SITES AND RULE SETS ---
# Define one entry per vCenter/site. At run time the script selects the matching
# site by comparing $env:ZertoHypervisorManagerIP (the vCenter the current
# operation is recovering INTO) against each site's VCenterIP. This lets the SAME
# script run on both ZVMs and behave correctly in either direction of a Move
# (Site A -> Site B, and later Site B -> Site A).
# Each site is configured independently with its own values. This template ships
# with per-site placeholders (<site_a_*> and <site_b_*>); fill in real values
# locally before running.
# Field reference (site):
#   Name      - friendly label used only in logging.
#   VCenterIP - MUST exactly match the hypervisor manager IP Zerto reports for
#               the site (verify against the verbose log if unsure).
#   VCUser    - vCenter account used to create the DRS objects.
#   VCPw      - password for that account.
#   Rules     - the site's rule sets, one @{ ... } block per rule set. Add more
#               blocks as needed.
# Field reference (rule set):
#   Name  - short label for the rule set, for example Prod or SQL. Use only
#           letters, digits, dash (-), and underscore (_). It is part of the DRS
#           object names and appears in the log. Each Name must be unique within
#           a site (ignoring case).
#   Hosts - ESXi host(s) the rule set's VMs must run on, one per line. All hosts
#           in one rule set must be in the same DRS cluster (a vSphere limit).
#           Different rule sets may use different clusters, and a host may be in
#           more than one rule set.
#   VMs   - the VM(s) this rule set pins, one per line. A VM keeps its name
#           across a Move or Failover, so list the same names at both sites. A VM
#           can be in only one rule set per site, because two MustRunOn rules on
#           one VM would conflict.
# List one value in quotes per line (no commas).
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
                    # add more hosts as needed, one per line
                )
                VMs   = @(
                    "<vm_name_01>"
                    "<vm_name_02>"
                    # add more VMs as needed, one per line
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
            # add more rule sets as needed, one @{ ... } block each
        )
    }
    @{
        Name      = "<site_b_name>"
        VCenterIP = "<site_b_vc_ip>"
        VCUser    = "<site_b_vc_username>"
        VCPw      = "<site_b_vc_password>"
        Rules     = @(
            @{
                Name  = "<site_b_rule_01_name>"
                Hosts = @(
                    "<site_b_rule_01_esxi_host_01>"
                    "<site_b_rule_01_esxi_host_02>"
                    # add more hosts as needed, one per line
                )
                VMs   = @(
                    "<vm_name_01>"
                    "<vm_name_02>"
                    # add more VMs as needed, one per line
                )
            }
            @{
                Name  = "<site_b_rule_02_name>"
                Hosts = @(
                    "<site_b_rule_02_esxi_host_01>"
                )
                VMs   = @(
                    "<vm_name_03>"
                )
            }
            # add more rule sets as needed, one @{ ... } block each
        )
    }
)

# --- DRS OBJECT NAME PREFIX ---
# Each rule set's DRS objects are named <prefix><rule set Name>_HostGroup,
# <prefix><rule set Name>_VMGroup, and <prefix><rule set Name>_MustRunOn. Use the
# same prefix on both sites' ZVMs. If you change the prefix, objects created
# under an earlier prefix are not touched: the next run creates a new set under
# the new prefix, and the old objects stay in vCenter until you remove them by
# hand.
$namePrefix = "Zerto_Created_"

# --- BEHAVIOR OPTIONS ---
# $ForceContinueOnError controls what happens if the script hits an error.
# Zerto reads the script's exit code: 0 = success (operation proceeds),
# 1 = failure (Zerto can fail or roll back the operation).
#   $true  = log the error but exit 0 (success), so the recovery operation
#            continues despite the script failure ("force continue on error").
#   $false = exit 1 (failure) on error (unless ZertoForce is True), so Zerto
#            sees the failure and can act on it.
# This setting is combined with Zerto's $env:ZertoForce variable: if EITHER this
# is $true OR ZertoForce is True, the script continues past errors and exits 0.
# Set this to $true to always force-continue regardless of the VPG's ZertoForce.
$ForceContinueOnError = $false

# NOTE: The selected site's vCenter, credentials, and rule sets (and the derived
# group/rule names) are resolved at run time in the "SELECT THE SITE" and "CHECK
# THE SITE CONFIGURATION" sections, once the operation check has confirmed this
# is a run phase.

# Run start time, used for the total run time in the summary block.
$scriptStart = Get-Date

# =============================================================================
#  OUTPUT LOCATION
# =============================================================================
# The log goes ONLY to $env:ZertoOutputDir, the directory Zerto provides and the
# only writable path on the restricted appliance. There is NO writability probe,
# NO candidate fallback, and NO temp or working-directory substitution: a direct
# Out-File -Append there is confirmed to succeed on the pod. On a manual run
# outside Zerto the variable is empty; only the first log line below is guarded so
# it does not throw, and no other directory is ever used.
$OutputFile = if ([string]::IsNullOrEmpty($env:ZertoOutputDir)) {
    $null
} else {
    Join-Path $env:ZertoOutputDir "affinity_rule_post_script_log.txt"
}

# Immediate first line, before the PowerCLI import and the operation switch, so a
# run is recorded even if later steps fail. Plain -Append; guarded only for the
# empty (manual-run) case (Join-Path on an empty path would otherwise throw).
if ($OutputFile) {
    "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [INFO] script started; operation=$env:ZertoOperation; logDir=$env:ZertoOutputDir" | Out-File -FilePath $OutputFile -Append
}

# =============================================================================
#  LOGGING HELPER
# =============================================================================
# Write-Log writes a timestamped, leveled line as a plain -Append to the
# $env:ZertoOutputDir log file, and also emits it to the appropriate output stream
# (best-effort, non-throwing) for on-screen visibility.
# Levels: INFO (default), VERBOSE, WARN, ERROR.
# VERBOSE lines are emitted only when -Verbose is supplied; otherwise they are
# skipped for BOTH the file and the screen. INFO, WARN, and ERROR reach the file.
# NON-INTERACTIVE DESIGN: the appliance launches this script headless, so the LOG
# FILE is the source of truth. Screen output uses the information, warning, and
# verbose streams, none of which throw, so a missing console cannot disrupt
# execution. The error stream is deliberately NOT used for ERROR lines, because
# depending on $ErrorActionPreference, writing to it can surface as a terminating
# error in a non-interactive session; ERROR lines go to the file and the
# information stream instead.
function Write-Log {
    param(
        [string]$Text,
        [ValidateSet("INFO","VERBOSE","WARN","ERROR")]
        [string]$Level = "INFO"
    )

    # Skip VERBOSE entirely (file and screen) unless -Verbose is active.
    if ($Level -eq "VERBOSE" -and $VerbosePreference -eq "SilentlyContinue") {
        return
    }

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "[$timestamp] [$Level] $Text"

    # File write: plain -Append to $env:ZertoOutputDir, which is confirmed writable
    # on the appliance. No probe and no fallback. (A manual run with no output
    # directory is out of scope; see OUTPUT LOCATION.)
    $line | Out-File -FilePath $OutputFile -Append

    # On-screen output via non-throwing streams (best-effort only).
    switch ($Level) {
        "VERBOSE" { Write-Verbose $line }
        "WARN"    { Write-Warning $line }
        default   { Write-Information $line -InformationAction Continue }
    }
}

# =============================================================================
#  HELPER: REMOVE DUPLICATE NAMES INSIDE ONE RULE SET
# =============================================================================
# Returns the names with any repeat removed (ignoring case; the first spelling is
# kept) and logs a WARN for each repeat. Used for a rule set's Hosts and VMs
# during the config check. A duplicate inside one rule set is harmless, so it is
# not an error.
function Select-UniqueName {
    param(
        [string[]]$Names,
        [string]$RuleSetLabel,
        [string]$Kind
    )
    $seen   = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $unique = @()
    foreach ($n in $Names) {
        if ($seen.Add($n)) {
            $unique += $n
        } else {
            Write-Log "Rule set $RuleSetLabel lists $Kind '$n' more than once; the extra copy is removed." "WARN"
        }
    }
    return $unique
}

# =============================================================================
#  HELPERS: DRS VM GROUP RECONFIGURE VIA RAW vSPHERE API
# =============================================================================
# New-DrsClusterGroup cannot create an empty VM group, and (before PowerCLI
# 12.1.0) Set-DrsClusterGroup -Add cannot add VMs to an empty group. Both the
# empty-group create and the empty-group populate paths therefore go through the
# raw vSphere API. ReconfigureComputeResource_Task is ASYNCHRONOUS, so the caller
# must wait for the task to commit before creating a rule that references the
# group by name.
function New-ClusterVmGroupSpec {
    param(
        [string]$Name,
        [ValidateSet("add","edit")]
        [string]$Operation,
        $VmMoRefs = $null
    )
    $spec = New-Object VMware.Vim.ClusterConfigSpecEx
    $groupSpec = New-Object VMware.Vim.ClusterGroupSpec
    $groupSpec.operation = [VMware.Vim.ArrayUpdateOperation]$Operation
    $groupSpec.Info = New-Object VMware.Vim.ClusterVmGroup
    $groupSpec.Info.Name = $Name
    if ($VmMoRefs) {
        $groupSpec.Info.Vm = [VMware.Vim.ManagedObjectReference[]]$VmMoRefs
    }
    $spec.GroupSpec += $groupSpec
    return $spec
}

function Invoke-ClusterReconfigAndWait {
    param(
        $ClusterView,
        $Spec,
        [string]$Description
    )
    # Returns nothing; throws on a non-success terminal task state.
    $taskMoRef = $ClusterView.ReconfigureComputeResource_Task($Spec, $true)
    $taskView  = Get-View -Id $taskMoRef
    while ($taskView.Info.State -eq "running" -or $taskView.Info.State -eq "queued") {
        Start-Sleep -Milliseconds 200
        $taskView.UpdateViewData("Info.State")
    }
    if ($taskView.Info.State -ne "success") {
        $taskErr = if ($taskView.Info.Error) { $taskView.Info.Error.LocalizedMessage } else { "unknown error" }
        throw "$Description failed (task state: $($taskView.Info.State)): $taskErr"
    }
}

# =============================================================================
#  RULE SET WORK: HOSTS, CLUSTER, VMS, THEN STEPS 1 TO 3
# =============================================================================
# Invoke-RuleSet does all the work for one rule set, in this order: resolve the
# hosts, find the single cluster, check DRS is enabled, resolve the VMs (skipping
# any VM in the wrong cluster), then Step 1 (host group), Step 2 (VM group), and
# Step 3 (rule). It throws on any error that should fail the rule set; the
# caller catches it and goes on with the next rule set.
# $AllHosts and $AllVms are the inventory lists fetched once for the whole run.
# $Result is the rule set's summary record. The caller creates it before the
# call, so the summary still shows what was learned if this function throws.
function Invoke-RuleSet {
    param(
        $RuleSet,
        $AllHosts,
        $AllVms,
        $Result
    )

    $hostNames     = @($RuleSet.Hosts)
    $vmNames       = @($RuleSet.VMs)
    $hostGroupName = $RuleSet.HostGroupName
    $vmGroupName   = $RuleSet.VmGroupName
    $ruleName      = $RuleSet.RuleName
    $tag           = "[$($RuleSet.Name)]"

    # --- RESOLVE THE RULE SET'S HOSTS ---
    # Exact-match filtering against the host list fetched once, so host names
    # containing PowerCLI wildcard characters ([ ] * ?) are matched literally.
    # Every host must resolve and they must share one DRS cluster, since a DRS
    # host group and its VM-to-Host rule live within a single cluster.
    Write-Log "$tag Resolving $($hostNames.Count) configured host(s)..." "VERBOSE"
    $vmhosts = @()
    foreach ($hn in $hostNames) {
        Write-Log "$tag Resolving host '$hn'..." "VERBOSE"
        $matchedHosts = @($AllHosts | Where-Object { $_.Name -eq $hn })
        if ($matchedHosts.Count -eq 0) {
            throw "Host '$hn' was not found on vCenter '$strVCenterIP'."
        }
        if ($matchedHosts.Count -gt 1) {
            throw "Host name '$hn' is ambiguous: $($matchedHosts.Count) hosts matched."
        }
        $vmhosts += $matchedHosts[0]
        Write-Log "$tag Host resolved: $($matchedHosts[0].Name) (State: $($matchedHosts[0].ConnectionState), Power: $($matchedHosts[0].PowerState))" "VERBOSE"
    }

    # --- DETERMINE THE CLUSTER (ALL HOSTS IN THE RULE SET MUST SHARE ONE) ---
    Write-Log "$tag Locating cluster for the resolved host(s)..." "VERBOSE"
    $clusters = @($vmhosts | ForEach-Object { Get-Cluster -VMHost $_ -ErrorAction SilentlyContinue } | Sort-Object -Property Id -Unique)
    if ($clusters.Count -eq 0) {
        throw "None of the hosts in rule set '$($RuleSet.Name)' are part of a DRS cluster. VM-to-Host affinity rules require the hosts to be in a cluster."
    }
    if ($clusters.Count -gt 1) {
        throw "Hosts in rule set '$($RuleSet.Name)' span multiple clusters ($($clusters.Name -join ', ')). All hosts in one rule set must be in the same DRS cluster."
    }
    $cluster = $clusters[0]
    $Result.Cluster = $cluster.Name
    Write-Log "$tag Host(s): $($vmhosts.Name -join ', ')"
    Write-Log "$tag Cluster: $($cluster.Name)"
    Write-Log "$tag Cluster DRS enabled: $($cluster.DrsEnabled), DRS mode: $($cluster.DrsAutomationLevel)" "VERBOSE"

    # --- VERIFY DRS IS ENABLED (REQUIRED FOR DRS GROUPS AND VM-TO-HOST RULES) ---
    if (-not $cluster.DrsEnabled) {
        throw "DRS is not enabled on cluster '$($cluster.Name)'. VM-to-Host affinity rules require DRS."
    }

    # --- WORK OUT WHICH HOSTS ARE IN THE CLUSTER (NO EXTRA VCENTER CALL) ---
    # Use the host list fetched once: a host in a cluster has that cluster as its
    # parent. Safety check: every host of this rule set is in the cluster, so each
    # must show up in that list. If one does not, the parent data cannot be
    # trusted here, so the VM cluster check is skipped with a WARN. vCenter then
    # rejects any VM outside the cluster, which fails the rule set.
    $clusterHostIds   = @($AllHosts | Where-Object { $_.ParentId -eq $cluster.Id } | ForEach-Object { $_.Id })
    $ruleHostsMissing = @($vmhosts | Where-Object { $clusterHostIds -notcontains $_.Id })
    $checkVmCluster   = ($ruleHostsMissing.Count -eq 0)
    if ($checkVmCluster) {
        Write-Log "$tag Cluster '$($cluster.Name)' has $($clusterHostIds.Count) host(s) in the inventory." "VERBOSE"
    } else {
        Write-Log "$tag Could not work out the hosts of cluster '$($cluster.Name)' from the host inventory; the VM cluster check is skipped for this rule set." "WARN"
    }

    # --- LOOK UP THE VM(S) (NON-FATAL: CONTINUE EVEN IF SOME ARE MISSING) ---
    # Exact-match each requested name against the VM list fetched once. This
    # keeps names with wildcard characters literal and avoids accidentally
    # matching multiple VMs via a wildcard in the name.
    $foundVms = @()
    $skipped  = 0
    foreach ($name in $vmNames) {
        Write-Log "$tag Looking up VM '$name'..." "VERBOSE"
        $vmMatches = @($AllVms | Where-Object { $_.Name -eq $name })
        if ($vmMatches.Count -eq 1) {
            $f = $vmMatches[0]
            $vmHostName = @($AllHosts | Where-Object { $_.Id -eq $f.VMHostId } | ForEach-Object { $_.Name }) -join ', '
            if (-not $vmHostName) { $vmHostName = "unknown" }
            if ($checkVmCluster) {
                if ([string]::IsNullOrEmpty($f.VMHostId)) {
                    # Cannot tell where the VM runs, so do not skip it here.
                    # vCenter rejects it if it is in the wrong cluster.
                    Write-Log "$tag Could not read the host of VM '$name'; the cluster check is skipped for this VM." "WARN"
                } elseif ($clusterHostIds -notcontains $f.VMHostId) {
                    Write-Log "$tag VM '$name' is on host '$vmHostName', which is not in cluster '$($cluster.Name)' - skipping it, because vCenter would reject it." "WARN"
                    $skipped++
                    continue
                }
            }
            $foundVms += $f
            Write-Log "$tag VM found: $($f.Name) (Power: $($f.PowerState), Host: $vmHostName, CPU: $($f.NumCpu), MemGB: $($f.MemoryGB))" "VERBOSE"
        } elseif ($vmMatches.Count -gt 1) {
            Write-Log "$tag VM name '$name' is ambiguous ($($vmMatches.Count) matches) - skipping to avoid pinning the wrong VM." "WARN"
            $skipped++
        } else {
            Write-Log "$tag VM '$name' NOT found - it will not be added to the group." "WARN"
            $skipped++
        }
    }
    $Result.Skipped = $skipped
    Write-Log "$tag VMs resolved: $($foundVms.Count) of $($vmNames.Count) requested."

    # --- STEP 1: HOST DRS GROUP (CREATED OR UPDATED) ---
    Write-Log "$tag Checking for existing host group '$hostGroupName'..." "VERBOSE"
    $hostGroup = Get-DrsClusterGroup -Cluster $cluster -Name $hostGroupName -ErrorAction SilentlyContinue
    if ($hostGroup) {
        # Member holds host objects, not Id strings, so collect their Ids first.
        # Comparing a host object to an Id string never matches. Null entries are
        # dropped so an empty group counts as 0 members, not 1.
        $existingHostIds = @($hostGroup.Member | Where-Object { $null -ne $_ } | ForEach-Object { $_.Id })
        Write-Log "$tag Host group '$hostGroupName' already exists (members: $($existingHostIds.Count))." "VERBOSE"
        # Idempotent add: only pass hosts that are not already members so a re-run
        # does not re-add an existing member. That hardens against version-dependent
        # behavior where re-adding an existing member can error on some PowerCLI or
        # vCenter builds.
        $hostsToAdd = @($vmhosts | Where-Object { $existingHostIds -notcontains $_.Id })
        if ($hostsToAdd.Count -gt 0) {
            Set-DrsClusterGroup -DrsClusterGroup $hostGroup -VMHost $hostsToAdd -Add -Confirm:$false -ErrorAction Stop | Out-Null
            Write-Log "$tag Host(s) added to existing group '$hostGroupName': $($hostsToAdd.Name -join ', ')"
        } else {
            Write-Log "$tag All configured host(s) already members of '$hostGroupName'; nothing to add."
        }
    } else {
        Write-Log "$tag Creating host group '$hostGroupName' with host(s): $($vmhosts.Name -join ', ')."
        New-DrsClusterGroup -Cluster $cluster -Name $hostGroupName -VMHost $vmhosts -ErrorAction Stop | Out-Null
        Write-Log "$tag Host group '$hostGroupName' created." "VERBOSE"
    }

    # --- STEP 2: VM DRS GROUP (CREATED EVEN IF NO VMS ARE PRESENT) ---
    Write-Log "$tag Checking for existing VM group '$vmGroupName'..." "VERBOSE"
    $vmGroup = Get-DrsClusterGroup -Cluster $cluster -Name $vmGroupName -ErrorAction SilentlyContinue
    if ($vmGroup) {
        # Member holds VM objects, not Id strings, so collect their Ids first. Null
        # entries are dropped so an empty group counts as 0 members, not 1, and
        # the empty-group path below (1.1 F2) is taken.
        $existingVmIds = @($vmGroup.Member | Where-Object { $null -ne $_ } | ForEach-Object { $_.Id })
        Write-Log "$tag VM group '$vmGroupName' already exists (members: $($existingVmIds.Count))."
        if ($foundVms.Count -gt 0) {
            # Idempotent add: only consider VMs that are not already members.
            $vmsToAdd = @($foundVms | Where-Object { $existingVmIds -notcontains $_.Id })
            $Result.AlreadyInGroup = $foundVms.Count - $vmsToAdd.Count
            if ($vmsToAdd.Count -eq 0) {
                Write-Log "$tag All resolved VM(s) already members of '$vmGroupName'; nothing to add."
            } elseif ($existingVmIds.Count -eq 0) {
                # The group exists but is EMPTY (created earlier with no VMs).
                # Set-DrsClusterGroup -Add cannot populate an empty group before
                # PowerCLI 12.1.0, so populate it through the raw vSphere API
                # instead. Correct on all PowerCLI versions (precautionary here,
                # since the appliance runs 13.3.0).
                Write-Log "$tag VM group '$vmGroupName' is empty; populating it via the vSphere API with $($vmsToAdd.Count) VM(s)."
                $moRefs = @($vmsToAdd | ForEach-Object { $_.ExtensionData.MoRef })
                $spec = New-ClusterVmGroupSpec -Name $vmGroupName -Operation "edit" -VmMoRefs $moRefs
                $clusterView = Get-View -Id $cluster.Id
                Invoke-ClusterReconfigAndWait -ClusterView $clusterView -Spec $spec -Description "Populate empty VM group '$vmGroupName'"
                $Result.Added = $vmsToAdd.Count
                Write-Log "$tag VM(s) added to group '$vmGroupName': $($vmsToAdd.Name -join ', ')" "VERBOSE"
            } else {
                # Group already has at least one member: Set-DrsClusterGroup -Add
                # is safe here on all supported versions.
                Write-Log "$tag Adding $($vmsToAdd.Count) VM(s) to existing VM group."
                Set-DrsClusterGroup -DrsClusterGroup $vmGroup -VM $vmsToAdd -Add -Confirm:$false -ErrorAction Stop | Out-Null
                $Result.Added = $vmsToAdd.Count
                Write-Log "$tag VM(s) added to group '$vmGroupName': $($vmsToAdd.Name -join ', ')" "VERBOSE"
            }
        }
    } else {
        if ($foundVms.Count -gt 0) {
            Write-Log "$tag Creating VM group '$vmGroupName' with $($foundVms.Count) VM(s)."
            New-DrsClusterGroup -Cluster $cluster -Name $vmGroupName -VM $foundVms -ErrorAction Stop | Out-Null
            $Result.Added = $foundVms.Count
            Write-Log "$tag VM group '$vmGroupName' created with: $($foundVms.Name -join ', ')" "VERBOSE"
        } else {
            # New-DrsClusterGroup requires at least one VM, so when none of the
            # target VMs exist yet we create an empty group via the vSphere API
            # directly. The rule is still built so it applies once VMs appear.
            Write-Log "$tag Creating empty VM group '$vmGroupName' (no target VMs present yet)."
            Write-Log "$tag Building ClusterConfigSpecEx with empty ClusterVmGroup via vSphere API..." "VERBOSE"
            $spec = New-ClusterVmGroupSpec -Name $vmGroupName -Operation "add"
            Write-Log "$tag Retrieving cluster view (MoRef: $($cluster.Id))..." "VERBOSE"
            $clusterView = Get-View -Id $cluster.Id
            Write-Log "$tag Calling ReconfigureComputeResource_Task and waiting for it to commit..." "VERBOSE"
            Invoke-ClusterReconfigAndWait -ClusterView $clusterView -Spec $spec -Description "Create empty VM group '$vmGroupName'"
            # Refresh the reference now that the group exists.
            $vmGroup = Get-DrsClusterGroup -Cluster $cluster -Name $vmGroupName -ErrorAction SilentlyContinue
            if (-not $vmGroup) {
                throw "Empty VM group '$vmGroupName' was reported created but could not be read back."
            }
            Write-Log "$tag Empty VM group '$vmGroupName' created." "VERBOSE"
        }
    }

    # --- STEP 3: VM-TO-HOST AFFINITY RULE (CREATED IF MISSING) ---
    # Type "MustRunOn" makes this a required rule: the VMs are confined to the
    # host group and cannot run elsewhere. For a preferential rule that still
    # allows other hosts, change -Type to ShouldRunOn.
    Write-Log "$tag Checking for existing rule '$ruleName'..." "VERBOSE"
    $rule = Get-DrsVMHostRule -Cluster $cluster -Name $ruleName -ErrorAction SilentlyContinue
    if ($rule) {
        Write-Log "$tag Rule '$ruleName' already exists, leaving it in place."
        # Leaving an existing rule untouched is correct: it binds the VM and host
        # groups BY NAME, and this script maintains those same-named groups, so
        # membership changes flow through automatically. The rule is NOT
        # auto-reconciled, but drift from the intended state is logged as a WARN so
        # manual changes are visible. Drift never fails the rule set.
        if (-not $rule.Enabled) {
            Write-Log "$tag Existing rule '$ruleName' is DISABLED; it will not enforce placement until re-enabled." "WARN"
        }
        # Get-DrsVMHostRule returns VMGroup and VMHostGroup objects and a Type value.
        # It has no VMGroupName, AffineHostGroupName, or Mandatory property.
        if ($rule.VMGroup -and $rule.VMGroup.Name -ne $vmGroupName) {
            Write-Log "$tag Existing rule '$ruleName' references VM group '$($rule.VMGroup.Name)', not '$vmGroupName'." "WARN"
        }
        if ($rule.VMHostGroup -and $rule.VMHostGroup.Name -ne $hostGroupName) {
            Write-Log "$tag Existing rule '$ruleName' references host group '$($rule.VMHostGroup.Name)', not '$hostGroupName'." "WARN"
        }
        if ($rule.Type -and "$($rule.Type)" -ne 'MustRunOn') {
            Write-Log "$tag Existing rule '$ruleName' is type $($rule.Type), not required (MustRunOn)." "WARN"
        }
    } else {
        Write-Log "$tag Creating VM-to-Host rule '$ruleName' (must run on host group)."
        New-DrsVMHostRule -Cluster $cluster -Name $ruleName `
            -VMGroup $vmGroupName -VMHostGroup $hostGroupName `
            -Type MustRunOn -ErrorAction Stop | Out-Null
        Write-Log "$tag Rule '$ruleName' created (Type: MustRunOn)." "VERBOSE"
    }

    if ($foundVms.Count -gt 0) {
        Write-Log "$tag Affinity rule configured: $($foundVms.Name -join ', ') must run on host(s): $($vmhosts.Name -join ', ')."
    } else {
        Write-Log "$tag Host group and rule in place; no target VM(s) resolved this run, so '$vmGroupName' is unchanged."
    }
    $Result.Result = "OK"
}

try {
    Write-Log "============================================================"
    Write-Log " Zerto Post-Recovery Script: Create VM-to-Host Affinity Rule"
    Write-Log " Started: $(Get-Date)"
    Write-Log " Script version: 1.2"
    Write-Log "============================================================"

    # --- DETERMINE THE ZERTO OPERATION ---
    $operation = $env:ZertoOperation
    if ([string]::IsNullOrEmpty($operation)) {
        $operation = "(none - run manually outside Zerto)"
    }
    Write-Log "Zerto operation: $operation"

    # Default to the configured VM names. The Test operation sets this flag, and
    # the " - testing recovery" suffix is then added to each rule set's VM names
    # in the CHECK THE SITE CONFIGURATION section.
    $isTestRun = $false

    # STRICT ALLOWLIST: the script acts only on the three explicit run phases
    # below. EVERY other value - any rollback (failover, move, or test teardown),
    # an empty value, or an undocumented operation - falls to the default branch
    # and exits without action. This guarantees the rule logic never runs during
    # a rollback, even though a post-recovery script also fires in that case.
    switch ($env:ZertoOperation) {
        # Failover Live - run normally.
        "FailoverBeforeCommit" {
            Write-Log "Operation 'FailoverBeforeCommit' (Failover Live): proceeding with affinity rule creation." "VERBOSE"
        }
        # Move - run normally.
        "MoveBeforeCommit" {
            Write-Log "Operation 'MoveBeforeCommit' (Move): proceeding with affinity rule creation." "VERBOSE"
        }
        # Failover Test - run, but target the test-named VMs.
        "Test" {
            $isTestRun = $true
            Write-Log "Operation 'Test' (Failover Test): ' - testing recovery' will be added to each rule set's VM names." "VERBOSE"
        }
        # Any other value - NO ACTION. Explicitly covers FailoverRollback,
        # MoveRollback, test teardown, an empty/unset value, or anything
        # undocumented. Exit before connecting so no rule work can occur.
        default {
            Write-Log "Operation '$operation' is not a run phase that should create the rule (rollback, test teardown, or unrecognized): no action taken. Exiting."
            # No action is a success, not a failure: exit 0 so Zerto does not
            # treat this run as a script failure.
            exit 0
        }
    }

    # --- SELECT THE SITE BASED ON THE RECOVERY TARGET VCENTER ---
    # $env:ZertoHypervisorManagerIP is the hypervisor manager (vCenter) this
    # operation is recovering INTO. Matching it against the configured sites lets
    # the same script, on either ZVM, pick the correct vCenter and rule sets.
    $hypervisorIP = $env:ZertoHypervisorManagerIP
    Write-Log "Recovery hypervisor manager IP (from Zerto): '$hypervisorIP'" "VERBOSE"
    if ([string]::IsNullOrEmpty($hypervisorIP)) {
        throw "ZertoHypervisorManagerIP is not set; cannot determine which site this operation is recovering into."
    }

    $matchedSites = @($sites | Where-Object { $_.VCenterIP -eq $hypervisorIP })
    if ($matchedSites.Count -eq 0) {
        throw "No configured site matches recovery hypervisor manager IP '$hypervisorIP'. Configured sites: $($sites.VCenterIP -join ', ')."
    }
    if ($matchedSites.Count -gt 1) {
        throw "Configuration error: $($matchedSites.Count) sites share VCenterIP '$hypervisorIP'. Site VCenterIP values must be unique."
    }
    $site = $matchedSites[0]

    # Resolve this site's connection values for the rest of the script.
    $strVCenterIP = $site.VCenterIP
    $strVCUser    = $site.VCUser
    $strVCPw      = $site.VCPw
    Write-Log "Selected site: $($site.Name) (vCenter $strVCenterIP)"

    # --- CHECK THE SITE CONFIGURATION (BEFORE THE POWERCLI IMPORT) ---
    # Check the selected site's rule sets before any module import or vCenter
    # connection, so a config mistake fails fast with a clear message. Only the
    # selected site is checked. Every problem found is logged as an ERROR, then
    # one error stops the run. A host or VM listed twice inside ONE rule set is
    # not an error: the extra copy is removed with a WARN.
    # Duplicate checks ignore case. The VM check runs on the configured names,
    # before the Test suffix is added.
    $configErrors   = @()
    $ruleSets       = @()
    $ruleSetConfigs = @($site.Rules | Where-Object { $null -ne $_ })
    $nameOwner      = [hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)   # rule set Name -> rule set label
    $vmOwner        = [hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)   # VM name -> rule set label
    if ($ruleSetConfigs.Count -eq 0) {
        $configErrors += "Site '$($site.Name)' has no rule sets in its Rules list."
    }
    for ($i = 0; $i -lt $ruleSetConfigs.Count; $i++) {
        $cfg   = $ruleSetConfigs[$i]
        $label = "#$($i + 1)"
        if ($cfg -isnot [System.Collections.IDictionary]) {
            $configErrors += "Rule set $label is not a @{ ... } block."
            continue
        }

        # Name: required, limited characters, unique within the site.
        $rsName = [string]$cfg.Name
        if ([string]::IsNullOrWhiteSpace($rsName)) {
            $configErrors += "Rule set $label has no Name."
        } else {
            $label = "$label ('$rsName')"
            if ($rsName -cnotmatch '\A[A-Za-z0-9_-]+\z') {
                $configErrors += "Rule set $label has a Name that is not allowed. Use only letters, digits, dash (-), and underscore (_)."
            }
            if ($nameOwner.ContainsKey($rsName)) {
                $configErrors += "Rule sets $($nameOwner[$rsName]) and $label have the same Name. Each rule set Name must be unique within a site (ignoring case)."
            } else {
                $nameOwner[$rsName] = $label
            }
        }

        # Hosts and VMs: at least one each. Blank entries are ignored, and a
        # repeat inside this rule set is removed with a WARN.
        $hostList = @($cfg.Hosts | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
        if ($hostList.Count -eq 0) {
            $configErrors += "Rule set $label has no Hosts."
        } else {
            $hostList = @(Select-UniqueName -Names $hostList -RuleSetLabel $label -Kind "host")
        }
        $vmList = @($cfg.VMs | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
        if ($vmList.Count -eq 0) {
            $configErrors += "Rule set $label has no VMs."
        } else {
            $vmList = @(Select-UniqueName -Names $vmList -RuleSetLabel $label -Kind "VM")
        }

        # A VM may be in only one rule set per site: two MustRunOn rules on one
        # VM would conflict.
        foreach ($vmName in $vmList) {
            if ($vmOwner.ContainsKey($vmName)) {
                $configErrors += "VM '$vmName' is listed in rule sets $($vmOwner[$vmName]) and $label. A VM can be in only one rule set per site, because two MustRunOn rules on one VM would conflict."
            } else {
                $vmOwner[$vmName] = $label
            }
        }

        # Test operation: target the test-named VMs. Keep the result an array.
        $targetVms = @($vmList)
        if ($isTestRun) {
            $targetVms = @($vmList | ForEach-Object { "$_ - testing recovery" })
        }

        $ruleSets += [pscustomobject]@{
            Name          = $rsName
            Hosts         = $hostList
            VMs           = $targetVms
            HostGroupName = "$namePrefix$($rsName)_HostGroup"
            VmGroupName   = "$namePrefix$($rsName)_VMGroup"
            RuleName      = "$namePrefix$($rsName)_MustRunOn"
        }
    }
    if ($configErrors.Count -gt 0) {
        foreach ($problem in $configErrors) {
            Write-Log "Config problem: $problem" "ERROR"
        }
        throw "Configuration check failed for site '$($site.Name)' with $($configErrors.Count) problem(s); see the 'Config problem' lines above. Nothing was changed in vCenter."
    }
    Write-Log "Configuration check passed: $($ruleSets.Count) rule set(s): $($ruleSets.Name -join ', ')."

    Write-Log "Output directory:  $env:ZertoOutputDir" "VERBOSE"
    Write-Log "Log file:          $OutputFile" "VERBOSE"
    Write-Log "Target vCenter:    $strVCenterIP" "VERBOSE"
    foreach ($rs in $ruleSets) {
        Write-Log "[$($rs.Name)] Target VM(s):   $($rs.VMs -join ', ')" "VERBOSE"
        Write-Log "[$($rs.Name)] Target host(s): $($rs.Hosts -join ', ')" "VERBOSE"
        Write-Log "[$($rs.Name)] Host group: $($rs.HostGroupName); VM group: $($rs.VmGroupName); rule: $($rs.RuleName)" "VERBOSE"
    }

    # --- IMPORT POWERCLI ---
    # Import only VMware.VimAutomation.Core rather than the full VMware.PowerCLI
    # meta-module. Core exports every cmdlet this script uses (Connect-VIServer,
    # Get-VMHost/Cluster/VM, Get-View, and the DRS group/rule cmdlets) plus the
    # VMware.Vim API types, and loads far faster by skipping the storage, NSX,
    # Horizon, vSAN, and other modules the full suite pulls in. Falls back to the
    # full meta-module if Core is unavailable.
    Write-Log "Importing VMware PowerCLI core module..." "VERBOSE"
    try {
        Import-Module VMware.VimAutomation.Core -ErrorAction Stop -Verbose:$false
        Write-Log "Imported VMware.VimAutomation.Core." "VERBOSE"
    } catch {
        Write-Log "VMware.VimAutomation.Core not available ($($_.Exception.Message)); falling back to VMware.PowerCLI." "WARN"
        Import-Module VMware.PowerCLI -ErrorAction Stop -Verbose:$false
        Write-Log "Imported VMware.PowerCLI (full suite)." "VERBOSE"
    }
    Write-Log "Module imported. Applying session-scoped PowerCLI configuration." "VERBOSE"

    # Scope = Session avoids writing to a (possibly read-only) user profile and
    # keeps the change from persisting on the appliance. Ignoring invalid certs,
    # declining CEIP, and using a single default server prevent prompts that would
    # hang a non-interactive run.
    Set-PowerCLIConfiguration -Scope Session -InvalidCertificateAction Ignore `
        -ParticipateInCEIP $false -DefaultVIServerMode Single -Confirm:$false -ErrorAction SilentlyContinue | Out-Null

    Write-Log "Connecting to vCenter '$strVCenterIP' as '$strVCUser'..." "VERBOSE"
    $viConn = Connect-VIServer -Server $strVCenterIP -Protocol https -User $strVCUser -Password $strVCPw -ErrorAction Stop
    Write-Log "Connected. Session: $($viConn.SessionId.Substring(0,8))... Version: $($viConn.Version) Build: $($viConn.Build)" "VERBOSE"

    # --- FETCH THE HOST AND VM INVENTORY ONCE ---
    # Every rule set reuses these two lists, so a run makes one host query and one
    # VM query no matter how many rule sets there are. This matters on large
    # vCenters and with the appliance pod's CPU limit.
    Write-Log "Retrieving host inventory..." "VERBOSE"
    $allHosts = @(Get-VMHost -ErrorAction Stop)
    Write-Log "Inventory returned $($allHosts.Count) host(s)." "VERBOSE"
    Write-Log "Retrieving VM inventory..." "VERBOSE"
    $allVms = @(Get-VM -ErrorAction SilentlyContinue)
    Write-Log "Inventory returned $($allVms.Count) VM(s)." "VERBOSE"

    # --- RUN EACH RULE SET ---
    # Each rule set has its own try/catch: a failure is logged and recorded, and
    # the next rule set still runs. The summary record is created here, before
    # the call, so it keeps what was learned even if Invoke-RuleSet throws.
    $results = @()
    foreach ($rs in $ruleSets) {
        $result = [pscustomobject]@{
            Name           = $rs.Name
            Cluster        = "(unknown)"
            Hosts          = ($rs.Hosts -join ', ')
            Added          = 0
            AlreadyInGroup = 0
            Skipped        = 0
            Result         = "FAILED"
            Error          = ""
        }
        $results += $result
        Write-Log "------------------------------------------------------------"
        Write-Log "[$($rs.Name)] Rule set started."
        try {
            Invoke-RuleSet -RuleSet $rs -AllHosts $allHosts -AllVms $allVms -Result $result
        } catch {
            $result.Result = "FAILED"
            $result.Error  = $_.Exception.Message
            Write-Log "[$($rs.Name)] Rule set FAILED: $($_.Exception.Message)" "ERROR"
            Write-Log "[$($rs.Name)] Failed at line $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim())" "VERBOSE"
        }
    }

    # --- SUMMARY BLOCK ---
    $failed  = @($results | Where-Object { $_.Result -ne "OK" })
    $elapsed = [int]((Get-Date) - $scriptStart).TotalSeconds
    Write-Log "============================================================"
    Write-Log " Summary: $($results.Count) rule set(s), $($results.Count - $failed.Count) OK, $($failed.Count) failed. Run time: $elapsed second(s)."
    foreach ($r in $results) {
        $line = " Rule set '$($r.Name)': cluster=$($r.Cluster); hosts=$($r.Hosts); VMs added=$($r.Added), already in group=$($r.AlreadyInGroup), skipped=$($r.Skipped); result=$($r.Result)"
        if ($r.Result -eq "OK") {
            Write-Log $line
        } else {
            Write-Log "$line; error=$($r.Error)" "ERROR"
        }
    }
    Write-Log "============================================================"

    Write-Log "Disconnecting from vCenter '$strVCenterIP'..." "VERBOSE"
    # Best-effort: a cleanup failure here must not divert a successful run into the
    # catch block, which would otherwise report failure to Zerto. The try/catch is
    # needed because -ErrorAction SilentlyContinue does not stop every error: if
    # the session is not found, Disconnect-VIServer throws an error that would
    # jump to the catch block and skip the summary error below.
    try { Disconnect-VIServer -Server $strVCenterIP -Confirm:$false -ErrorAction SilentlyContinue | Out-Null } catch { }

    # If any rule set failed, raise one summary error so the catch block below
    # and its force evaluation decide the exit code, exactly as for any other
    # error.
    if ($failed.Count -gt 0) {
        throw "$($failed.Count) of $($results.Count) rule set(s) failed: $($failed.Name -join ', '). See the rule set ERROR lines and the summary above."
    }

    Write-Log " Completed: $(Get-Date)"
    # Success: report exit code 0 to Zerto.
    exit 0
}
catch {
    # --- ERROR HANDLING ---
    # Log full diagnostics, clean up any open session, then decide whether the
    # failure should fail the recovery (see the force evaluation below).
    # Record the full exception. Minimal guard: a logging failure here must not
    # mask the real exception or crash before the force evaluation runs below.
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $diag = @(
        "[$ts] [ERROR] Operation failed: $($_.Exception.Message)"
        "[$ts] [ERROR] Exception type:    $($_.Exception.GetType().FullName)"
        "[$ts] [ERROR] Failed at line:    $($_.InvocationInfo.ScriptLineNumber)"
        "[$ts] [ERROR] Offending command: $($_.InvocationInfo.Line.Trim())"
        "[$ts] [ERROR] Stack trace:"
        $_.ScriptStackTrace
    )
    try { $diag | Out-File -FilePath $OutputFile -Append -ErrorAction Stop } catch { }
    $diag | ForEach-Object { Write-Information $_ -InformationAction Continue }

    # Best-effort cleanup of any open vCenter session. The try/catch is needed:
    # with no open session (the error came before or during the connection, or
    # the session was already closed), Disconnect-VIServer throws an error that
    # -ErrorAction SilentlyContinue does not stop, and the force evaluation below
    # would never run.
    try { Disconnect-VIServer -Server * -Confirm:$false -ErrorAction SilentlyContinue | Out-Null } catch { }

    # FORCE EVALUATION - decide whether to fail the recovery. Two inputs combine:
    #   1. $ForceContinueOnError - the script-level setting in CONFIGURATION.
    #   2. $env:ZertoForce       - the per-operation value Zerto passes (string
    #                              "True"/"False"; defaults to False when unset).
    # If EITHER indicates force, continue past the error and exit 0.
    $zertoForce = $false
    if (-not [string]::IsNullOrEmpty($env:ZertoForce)) {
        # ZertoForce arrives as the string "True"/"False"; parse it safely.
        [bool]::TryParse($env:ZertoForce, [ref]$zertoForce) | Out-Null
    }
    $force = $ForceContinueOnError -or $zertoForce
    Write-Log "Force evaluation: ForceContinueOnError=$ForceContinueOnError, ZertoForce=$zertoForce -> force=$force" "ERROR"

    if ($force) {
        Write-Log "Force is enabled: not failing the recovery despite the error. Exiting 0." "ERROR"
        exit 0
    } else {
        Write-Log "Force is disabled: reporting failure to Zerto. Exiting 1." "ERROR"
        exit 1
    }
}
