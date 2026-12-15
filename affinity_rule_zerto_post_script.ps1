# =============================================================================
# ZERTO POST-RECOVERY SCRIPT: CREATE VM-TO-HOST AFFINITY RULE
# =============================================================================
# OVERVIEW
# -----------------------------------------------------------------------------
# This is a Zerto post-recovery script (PowerShell Core) that pins one or more
# protected VMs to a specific set of ESXi hosts at the recovery site by creating
# a vSphere DRS VM-to-Host affinity rule. After a failover or move, it ensures
# the recovered VMs run only on the hosts you designate.
#
# To do this, the script creates three vSphere DRS objects in the recovery
# cluster:
#
#   1. A host DRS group containing the designated host(s).
#   2. A VM DRS group containing the protected VM(s).
#   3. A "MustRunOn" VM-to-Host rule binding the VM group to the host group,
#      confining the VMs to that set of hosts (and no hosts outside it).
# 
# All three carry a "Zerto_Created_" name prefix so they are easy to identify.
# The script is built for a two-site, bidirectional setup. The SAME file is
# deployed to BOTH ZVMs; at run time it detects which site it is recovering into
# and applies that site's vCenter, credentials, and hosts automatically. This
# supports moving workloads from Site A to Site B and, later, back again,
# without maintaining two separate scripts.
# The script is idempotent and safe to run repeatedly: existing groups and rules
# are reused and added to rather than duplicated.
# 
# HOW TO USE
# -----------------------------------------------------------------------------
# 1. Edit the CONFIGURATION section below:
#      - $sites: one entry per vCenter/site (name, vCenter IP, credentials, and
#        the host(s) to pin to). The VCenterIP MUST match the value Zerto reports
#        in $env:ZertoHypervisorManagerIP for that site.
#      - $baseVmNames: the VM(s) to pin (names are assumed identical at both
#        sites).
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
#   - DRS enabled on the recovery cluster (VM-to-Host rules require DRS).
#   - All hosts listed for a site must belong to the same DRS cluster.
# OPERATION BEHAVIOR (driven by $env:ZertoOperation)
# -----------------------------------------------------------------------------
#   FailoverBeforeCommit (Failover Live) - runs; creates the rule, updates group membership.
#   MoveBeforeCommit     (Move)          - runs; creates the rule, updates group membership.
#   Test                 (Failover Test) - runs, but appends " - testing
#                                          recovery" to each VM name to target
#                                          the test VMs.
#   Any other value                      - NO ACTION; exits cleanly (0) before
#                                          connecting. This covers failover
#                                          rollback, move rollback, test
#                                          teardown, and any empty or
#                                          unrecognized value, guaranteeing the
#                                          rule logic never runs during rollback.
# SCRIPT EXIT CODES
# -----------------------------------------------------------------------------
#   0 = success, or a no-action operation (e.g. rollback).
#   1 = an error occurred and force-continue was not enabled.
# On error the behavior is governed by $ForceContinueOnError combined with
# Zerto's $env:ZertoForce (see the CONFIGURATION and catch sections).
# LOGGING
# -----------------------------------------------------------------------------
# INFO, WARN, and ERROR lines go to the log file via a plain Out-File -Append (not
# guarded, so it can throw on a bad path); the catch block keeps one guarded write for
# the exception diagnostics. VERBOSE lines are written (to both file and screen) only
# when -Verbose is supplied.
# SCRIPT VERSION AND CHANGE LOG
# -----------------------------------------------------------------------------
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

# --- SITES ---
# Define one entry per vCenter/site. At run time the script selects the matching
# site by comparing $env:ZertoHypervisorManagerIP (the vCenter the current
# operation is recovering INTO) against each site's VCenterIP. This lets the SAME
# script run on both ZVMs and behave correctly in either direction of a Move
# (Site A -> Site B, and later Site B -> Site A).
# Each site is configured independently with its own values. This template ships
# with per-site placeholders (<site_a_*> and <site_b_*>); fill in real values
# locally before running.
# Field reference:
#   Name      - friendly label used only in logging.
#   VCenterIP - MUST exactly match the hypervisor manager IP Zerto reports for
#               the site (verify against the verbose log if unsure).
#   VCUser    - vCenter account used to create the DRS objects.
#   VCPw      - password for that account.
#   Hosts     - ESXi host(s) the VM(s) must run on at this site, one per line; add
#               more as needed. All hosts for a site must be in the same DRS cluster.
$sites = @(
    @{
        Name      = "<site_a_name>"
        VCenterIP = "<site_a_vc_ip>"
        VCUser    = "<site_a_vc_username>"
        VCPw      = "<site_a_vc_password>"
        Hosts     = @(
            "<site_a_esxi_host_01>"
            "<site_a_esxi_host_02>"
            # "<site_a_esxi_host_03>"   # add more hosts as needed, one per line
        )
    }
    @{
        Name      = "<site_b_name>"
        VCenterIP = "<site_b_vc_ip>"
        VCUser    = "<site_b_vc_username>"
        VCPw      = "<site_b_vc_password>"
        Hosts     = @(
            "<site_b_esxi_host_01>"
            "<site_b_esxi_host_02>"
            # "<site_b_esxi_host_03>"   # add more hosts as needed, one per line
        )
    }
)


# --- VMS TO PIN ---
# A single shared list of VM(s) to include in the rule. The same names apply to
# both sites because a VM keeps its name across a Move or Failover. List one VM in
# quotes per line (no commas), and add more as needed; all listed VMs share the
# single rule. This template uses <vm_name_*> placeholders; fill in real values
# locally.
$baseVmNames  = @(
    "<vm_name_01>"
    "<vm_name_02>"
    # "<vm_name_03>"   # add more VMs as needed, one per line
)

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

# NOTE: The selected site's vCenter, credentials, and hosts (and the derived
# group/rule names) are resolved at run time in the "SELECT THE SITE" section,
# once the operation check has confirmed this is a run phase.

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

try {
    Write-Log "============================================================"
    Write-Log " Zerto Post-Recovery Script: Create VM-to-Host Affinity Rule"
    Write-Log " Started: $(Get-Date)"
    Write-Log " Script version: 1.1"
    Write-Log "============================================================"

    # --- DETERMINE THE ZERTO OPERATION ---
    $operation = $env:ZertoOperation
    if ([string]::IsNullOrEmpty($operation)) {
        $operation = "(none - run manually outside Zerto)"
    }
    Write-Log "Zerto operation: $operation"

    # Default to the base VM names. The Test operation appends a suffix below.
    $vmNames = $baseVmNames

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
            $vmNames = @($baseVmNames | ForEach-Object { "$_ - testing recovery" })
            Write-Log "Operation 'Test' (Failover Test): targeting VM name(s): $($vmNames -join ', ')." "VERBOSE"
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
    # the same script, on either ZVM, pick the correct vCenter and hosts.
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
    $hostNames    = @($site.Hosts)
    Write-Log "Selected site: $($site.Name) (vCenter $strVCenterIP, host(s): $($hostNames -join ', '))"
    if ($hostNames.Count -eq 0) {
        throw "Site '$($site.Name)' has no hosts configured in its Hosts array."
    }

    # --- DERIVED NAMES (FIXED; INDEPENDENT OF HOST/VM COUNT) ---
    # Fixed names keep the created objects stable and easy to identify regardless
    # of how many hosts or VMs are configured.
    $vmGroupName   = "Zerto_Created_VMGroup"
    $hostGroupName = "Zerto_Created_HostGroup"
    $ruleName      = "Zerto_Created_MustRunOn"

    Write-Log "Output directory:  $OutputPath" "VERBOSE"
    Write-Log "Log file:          $OutputFile" "VERBOSE"
    Write-Log "Target vCenter:    $strVCenterIP" "VERBOSE"
    Write-Log "Target VM(s):      $($vmNames -join ', ')" "VERBOSE"
    Write-Log "Target host(s):    $($hostNames -join ', ')" "VERBOSE"
    Write-Log "VM group name:     $vmGroupName" "VERBOSE"
    Write-Log "Host group name:   $hostGroupName" "VERBOSE"
    Write-Log "Rule name:         $ruleName" "VERBOSE"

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
    # keeps the change from persisting on the appliance. Ignoring invalid certs
    # and declining CEIP prevents prompts that would hang a non-interactive run.
    Set-PowerCLIConfiguration -Scope Session -InvalidCertificateAction Ignore `
        -ParticipateInCEIP $false -Confirm:$false -ErrorAction SilentlyContinue | Out-Null

    Write-Log "Connecting to vCenter '$strVCenterIP' as '$strVCUser'..." "VERBOSE"
    $viConn = Connect-VIServer -Server $strVCenterIP -Protocol https -User $strVCUser -Password $strVCPw -ErrorAction Stop
    Write-Log "Connected. Session: $($viConn.SessionId.Substring(0,8))... Version: $($viConn.Version) Build: $($viConn.Build)" "VERBOSE"

    # --- RESOLVE ALL CONFIGURED HOSTS ---
    # Resolve via Get-VMHost with exact-match filtering so host names containing
    # PowerCLI wildcard characters ([ ] * ?) are matched literally. Every host
    # must resolve and they must share one DRS cluster, since a DRS host group and
    # its VM-to-Host rule live within a single cluster.
    Write-Log "Resolving $($hostNames.Count) configured host(s)..." "VERBOSE"
    $allHosts = Get-VMHost -ErrorAction Stop
    $vmhosts = @()
    foreach ($hn in $hostNames) {
        Write-Log "Resolving host '$hn'..." "VERBOSE"
        $matchedHosts = @($allHosts | Where-Object { $_.Name -eq $hn })
        if ($matchedHosts.Count -eq 0) {
            throw "Host '$hn' was not found on vCenter '$strVCenterIP'."
        }
        if ($matchedHosts.Count -gt 1) {
            throw "Host name '$hn' is ambiguous: $($matchedHosts.Count) hosts matched."
        }
        $vmhosts += $matchedHosts[0]
        Write-Log "Host resolved: $($matchedHosts[0].Name) (State: $($matchedHosts[0].ConnectionState), Power: $($matchedHosts[0].PowerState))" "VERBOSE"
    }

    # --- DETERMINE THE CLUSTER (ALL HOSTS MUST SHARE ONE) ---
    Write-Log "Locating cluster for the resolved host(s)..." "VERBOSE"
    $clusters = @($vmhosts | ForEach-Object { Get-Cluster -VMHost $_ -ErrorAction SilentlyContinue } | Sort-Object -Property Id -Unique)
    if ($clusters.Count -eq 0) {
        throw "None of the configured hosts are part of a DRS cluster. VM-to-Host affinity rules require the hosts to be in a cluster."
    }
    if ($clusters.Count -gt 1) {
        throw "Configured hosts span multiple clusters ($($clusters.Name -join ', ')). All hosts for one rule must be in the same DRS cluster."
    }
    $cluster = $clusters[0]
    Write-Log "Host(s): $($vmhosts.Name -join ', ')"
    Write-Log "Cluster: $($cluster.Name)"
    Write-Log "Cluster DRS enabled: $($cluster.DrsEnabled), DRS mode: $($cluster.DrsAutomationLevel)" "VERBOSE"

    # --- VERIFY DRS IS ENABLED (REQUIRED FOR DRS GROUPS AND VM-TO-HOST RULES) ---
    if (-not $cluster.DrsEnabled) {
        throw "DRS is not enabled on cluster '$($cluster.Name)'. VM-to-Host affinity rules require DRS."
    }

    # --- LOOK UP THE VM(S) (NON-FATAL: CONTINUE EVEN IF SOME ARE MISSING) ---
    # Fetch the full VM inventory ONCE, then exact-match each requested name
    # against it. Exact-match filtering keeps names with wildcard characters
    # literal and avoids accidentally matching multiple VMs via a wildcard in the
    # name. Fetching once (rather than calling Get-VM per name) avoids repeated
    # full-inventory enumerations on large vCenters, mirroring host resolution.
    Write-Log "Retrieving VM inventory..." "VERBOSE"
    $allVms = @(Get-VM -ErrorAction SilentlyContinue)
    Write-Log "Inventory returned $($allVms.Count) VM(s)." "VERBOSE"
    $foundVms = @()
    foreach ($name in $vmNames) {
        Write-Log "Looking up VM '$name'..." "VERBOSE"
        $vmMatches = @($allVms | Where-Object { $_.Name -eq $name })
        if ($vmMatches.Count -eq 1) {
            $foundVms += $vmMatches[0]
            $f = $vmMatches[0]
            Write-Log "VM found: $($f.Name) (Power: $($f.PowerState), Host: $($f.VMHost.Name), CPU: $($f.NumCpu), MemGB: $($f.MemoryGB))" "VERBOSE"
        } elseif ($vmMatches.Count -gt 1) {
            Write-Log "VM name '$name' is ambiguous ($($vmMatches.Count) matches) - skipping to avoid pinning the wrong VM." "WARN"
        } else {
            Write-Log "VM '$name' NOT found - it will not be added to the group." "WARN"
        }
    }
    Write-Log "VMs resolved: $($foundVms.Count) of $($vmNames.Count) requested."

    # --- STEP 1: HOST DRS GROUP (CREATED OR UPDATED) ---
    Write-Log "Checking for existing host group '$hostGroupName'..." "VERBOSE"
    $hostGroup = Get-DrsClusterGroup -Cluster $cluster -Name $hostGroupName -ErrorAction SilentlyContinue
    if ($hostGroup) {
        # Member holds host objects, not Id strings, so collect their Ids first.
        # Comparing a host object to an Id string never matches.
        $existingHostIds = @($hostGroup.Member | ForEach-Object { $_.Id })
        Write-Log "Host group '$hostGroupName' already exists (members: $($existingHostIds.Count))." "VERBOSE"
        # Idempotent add: only pass hosts that are not already members so a re-run
        # does not re-add an existing member. That hardens against version-dependent
        # behavior where re-adding an existing member can error on some PowerCLI or
        # vCenter builds.
        $hostsToAdd = @($vmhosts | Where-Object { $existingHostIds -notcontains $_.Id })
        if ($hostsToAdd.Count -gt 0) {
            Set-DrsClusterGroup -DrsClusterGroup $hostGroup -VMHost $hostsToAdd -Add -Confirm:$false | Out-Null
            Write-Log "Host(s) added to existing group '$hostGroupName': $($hostsToAdd.Name -join ', ')"
        } else {
            Write-Log "All configured host(s) already members of '$hostGroupName'; nothing to add."
        }
    } else {
        Write-Log "Creating host group '$hostGroupName' with host(s): $($vmhosts.Name -join ', ')."
        New-DrsClusterGroup -Cluster $cluster -Name $hostGroupName -VMHost $vmhosts | Out-Null
        Write-Log "Host group '$hostGroupName' created." "VERBOSE"
    }

    # --- STEP 2: VM DRS GROUP (CREATED EVEN IF NO VMS ARE PRESENT) ---
    Write-Log "Checking for existing VM group '$vmGroupName'..." "VERBOSE"
    $vmGroup = Get-DrsClusterGroup -Cluster $cluster -Name $vmGroupName -ErrorAction SilentlyContinue
    if ($vmGroup) {
        # Member holds VM objects, not Id strings, so collect their Ids first.
        $existingVmIds = @($vmGroup.Member | ForEach-Object { $_.Id })
        Write-Log "VM group '$vmGroupName' already exists (members: $($existingVmIds.Count))."
        if ($foundVms.Count -gt 0) {
            # Idempotent add: only consider VMs that are not already members.
            $vmsToAdd = @($foundVms | Where-Object { $existingVmIds -notcontains $_.Id })
            if ($vmsToAdd.Count -eq 0) {
                Write-Log "All resolved VM(s) already members of '$vmGroupName'; nothing to add." "VERBOSE"
            } elseif ($existingVmIds.Count -eq 0) {
                # The group exists but is EMPTY (created earlier with no VMs).
                # Set-DrsClusterGroup -Add cannot populate an empty group before
                # PowerCLI 12.1.0, so populate it through the raw vSphere API
                # instead. Correct on all PowerCLI versions (precautionary here,
                # since the appliance runs 13.3.0).
                Write-Log "VM group '$vmGroupName' is empty; populating it via the vSphere API with $($vmsToAdd.Count) VM(s)."
                $moRefs = @($vmsToAdd | ForEach-Object { $_.ExtensionData.MoRef })
                $spec = New-ClusterVmGroupSpec -Name $vmGroupName -Operation "edit" -VmMoRefs $moRefs
                $clusterView = Get-View -Id $cluster.Id
                Invoke-ClusterReconfigAndWait -ClusterView $clusterView -Spec $spec -Description "Populate empty VM group '$vmGroupName'"
                Write-Log "VM(s) added to group '$vmGroupName': $($vmsToAdd.Name -join ', ')" "VERBOSE"
            } else {
                # Group already has at least one member: Set-DrsClusterGroup -Add
                # is safe here on all supported versions.
                Write-Log "Adding $($vmsToAdd.Count) VM(s) to existing VM group."
                Set-DrsClusterGroup -DrsClusterGroup $vmGroup -VM $vmsToAdd -Add -Confirm:$false | Out-Null
                Write-Log "VM(s) added to group '$vmGroupName': $($vmsToAdd.Name -join ', ')" "VERBOSE"
            }
        }
    } else {
        if ($foundVms.Count -gt 0) {
            Write-Log "Creating VM group '$vmGroupName' with $($foundVms.Count) VM(s)."
            New-DrsClusterGroup -Cluster $cluster -Name $vmGroupName -VM $foundVms | Out-Null
            Write-Log "VM group '$vmGroupName' created with: $($foundVms.Name -join ', ')" "VERBOSE"
        } else {
            # New-DrsClusterGroup requires at least one VM, so when none of the
            # target VMs exist yet we create an empty group via the vSphere API
            # directly. The rule is still built so it applies once VMs appear.
            Write-Log "Creating empty VM group '$vmGroupName' (no target VMs present yet)."
            Write-Log "Building ClusterConfigSpecEx with empty ClusterVmGroup via vSphere API..." "VERBOSE"
            $spec = New-ClusterVmGroupSpec -Name $vmGroupName -Operation "add"
            Write-Log "Retrieving cluster view (MoRef: $($cluster.Id))..." "VERBOSE"
            $clusterView = Get-View -Id $cluster.Id
            Write-Log "Calling ReconfigureComputeResource_Task and waiting for it to commit..." "VERBOSE"
            Invoke-ClusterReconfigAndWait -ClusterView $clusterView -Spec $spec -Description "Create empty VM group '$vmGroupName'"
            # Refresh the reference now that the group exists.
            $vmGroup = Get-DrsClusterGroup -Cluster $cluster -Name $vmGroupName -ErrorAction SilentlyContinue
            if (-not $vmGroup) {
                throw "Empty VM group '$vmGroupName' was reported created but could not be read back."
            }
            Write-Log "Empty VM group '$vmGroupName' created." "VERBOSE"
        }
    }

    # --- STEP 3: VM-TO-HOST AFFINITY RULE (CREATED IF MISSING) ---
    # Type "MustRunOn" makes this a required rule: the VMs are confined to the
    # host group and cannot run elsewhere. For a preferential rule that still
    # allows other hosts, change -Type to ShouldRunOn.
    Write-Log "Checking for existing rule '$ruleName'..." "VERBOSE"
    $rule = Get-DrsVMHostRule -Cluster $cluster -Name $ruleName -ErrorAction SilentlyContinue
    if ($rule) {
        Write-Log "Rule '$ruleName' already exists, leaving it in place."
        # Leaving an existing rule untouched is correct: it binds the VM and host
        # groups BY NAME, and this script maintains those same-named groups, so
        # membership changes flow through automatically. The rule is NOT
        # auto-reconciled, but drift from the intended state is logged as a WARN so
        # manual changes are visible.
        if (-not $rule.Enabled) {
            Write-Log "Existing rule '$ruleName' is DISABLED; it will not enforce placement until re-enabled." "WARN"
        }
        # Get-DrsVMHostRule returns VMGroup and VMHostGroup objects and a Type value.
        # It has no VMGroupName, AffineHostGroupName, or Mandatory property.
        if ($rule.VMGroup -and $rule.VMGroup.Name -ne $vmGroupName) {
            Write-Log "Existing rule '$ruleName' references VM group '$($rule.VMGroup.Name)', not '$vmGroupName'." "WARN"
        }
        if ($rule.VMHostGroup -and $rule.VMHostGroup.Name -ne $hostGroupName) {
            Write-Log "Existing rule '$ruleName' references host group '$($rule.VMHostGroup.Name)', not '$hostGroupName'." "WARN"
        }
        if ($rule.Type -and "$($rule.Type)" -ne 'MustRunOn') {
            Write-Log "Existing rule '$ruleName' is preferential (ShouldRunOn), not required (MustRunOn)." "WARN"
        }
    } else {
        Write-Log "Creating VM-to-Host rule '$ruleName' (must run on host group)."
        New-DrsVMHostRule -Cluster $cluster -Name $ruleName `
            -VMGroup $vmGroupName -VMHostGroup $hostGroupName `
            -Type MustRunOn | Out-Null
        Write-Log "Rule '$ruleName' created (Type: MustRunOn)." "VERBOSE"
    }

    Write-Log ""
    if ($foundVms.Count -gt 0) {
        Write-Log "Affinity rule configured: $($foundVms.Name -join ', ') must run on host(s): $($vmhosts.Name -join ', ')."
    } else {
        Write-Log "Host group and rule in place; no target VM(s) resolved this run, so '$vmGroupName' is unchanged."
    }

    Write-Log "Disconnecting from vCenter '$strVCenterIP'..." "VERBOSE"
    # Best-effort: a cleanup failure here must not divert a successful run into the
    # catch block, which would otherwise report failure to Zerto.
    Disconnect-VIServer -Server $strVCenterIP -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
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

    # Best-effort cleanup of any open vCenter session.
    Disconnect-VIServer -Server * -Confirm:$false -ErrorAction SilentlyContinue | Out-Null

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
