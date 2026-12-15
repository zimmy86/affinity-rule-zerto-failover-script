# =============================================================================
# ZERTO POST-RECOVERY SCRIPT: CREATE VM-TO-HOST AFFINITY RULE
# =============================================================================
# Version: 1.2. Changes are in CHANGELOG.md; the full guide is in README.md.
#
# OVERVIEW
# -----------------------------------------------------------------------------
# A Zerto post-recovery script (PowerShell Core) that pins recovered VMs to
# chosen ESXi hosts with vSphere DRS VM-to-Host rules.
# Each site has one or more rule sets. A rule set is a Name, a list of Hosts,
# and a list of VMs. For each rule set, the script creates these objects in
# the cluster that holds its hosts:
#   <prefix><Name>_HostGroup   host DRS group with the rule set's hosts
#   <prefix><Name>_VMGroup     VM DRS group with the rule set's VMs
#   <prefix><Name>_MustRunOn   rule that keeps those VMs on those hosts
# The default prefix is "Zerto_Created_". Existing objects are reused, so a
# re-run is safe. If one rule set fails, the others still run.
# The SAME file goes on BOTH ZVMs. At run time it picks the site whose
# VCenterIP matches $env:ZertoHypervisorManagerIP.
#
# HOW TO USE
# -----------------------------------------------------------------------------
# 1. Fill in the CONFIGURATION section: $sites (with each site's Rules),
#    $namePrefix, and $ForceContinueOnError.
# 2. Upload the script to the ZVM appliance recovery script repository
#    ("Manage Recovery Scripts") and copy its path.
# 3. Paste the path into the POST-RECOVERY SCRIPT field on the VPG's Recovery
#    tab. Use the same file on both sites' ZVMs.
# 4. Read the log at $env:ZertoOutputDir/affinity_rule_post_script_log.txt.
#    Each rule set's log lines start with [<rule set name>], and the log ends
#    with a summary block with one line per rule set. Add -Verbose for a
#    detailed trace.
#
# REQUIREMENTS
# -----------------------------------------------------------------------------
#   - PowerShell Core and VMware PowerCLI (both on the ZVM appliance).
#   - DRS enabled on each cluster that holds a rule set's hosts.
#   - All hosts in one rule set in the same DRS cluster.
#
# OPERATIONS ($env:ZertoOperation)
# -----------------------------------------------------------------------------
#   FailoverBeforeCommit   Failover Live: runs.
#   MoveBeforeCommit       Move: runs.
#   Test                   Failover Test: runs on "<VM name> - testing recovery".
#   Anything else          No action, exit 0 (rollbacks, test teardown, empty).
#
# EXIT CODES
# -----------------------------------------------------------------------------
#   0  Success, or no action.
#   1  An error, including a failed config check or a failed rule set. If
#      $ForceContinueOnError or $env:ZertoForce is True, the exit code is 0.
# =============================================================================

[CmdletBinding()]
param()

# =============================================================================
#  CONFIGURATION - EDIT THESE VALUES FOR YOUR ENVIRONMENT
# =============================================================================

# --- SITES AND RULE SETS ---
# One entry per site. The script picks the site whose VCenterIP matches
# $env:ZertoHypervisorManagerIP (the vCenter being recovered into), so the same
# file works in both directions. Replace every <...> placeholder.
# Site fields:
#   Name      - label used only in the log.
#   VCenterIP - must exactly match the hypervisor manager IP Zerto reports for
#               the site (check the verbose log if unsure).
#   VCUser    - vCenter account that creates the DRS objects.
#   VCPw      - password for that account.
#   Rules     - the site's rule sets, one @{ ... } block each.
# Rule set fields:
#   Name  - short label, for example Prod or SQL. Letters, digits, dash (-), and
#           underscore (_) only. It is part of the DRS object names and the log.
#           Must be unique within a site (ignoring case).
#   Hosts - ESXi host(s) the VMs must run on. All hosts in one rule set must be
#           in the same DRS cluster (a vSphere limit). Different rule sets may
#           use different clusters, and a host may be in more than one rule set.
#   VMs   - the VM(s) to pin. A VM keeps its name across a Move or Failover, so
#           list the same names at both sites. A VM can be in only one rule set
#           per site, because two MustRunOn rules on one VM would conflict.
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
# Objects are named <prefix><Name>_HostGroup, _VMGroup, and _MustRunOn. Use the
# same prefix on both ZVMs. If you change it, objects under an earlier prefix
# are not touched: the next run creates a new set, and the old objects stay in
# vCenter until you remove them by hand.
$namePrefix = "Zerto_Created_"

# --- BEHAVIOR OPTIONS ---
# What happens on an error. Zerto reads the exit code: 0 = success (the
# operation goes on), 1 = failure (Zerto can fail or roll back the operation).
#   $true  = log the error but exit 0, so the recovery goes on anyway.
#   $false = exit 1, so Zerto sees the failure (unless ZertoForce is True).
# If EITHER this is $true OR Zerto's $env:ZertoForce is True, the script exits 0
# after an error.
$ForceContinueOnError = $false

# Run start time, used for the total run time in the summary block.
$scriptStart = Get-Date

# =============================================================================
#  OUTPUT LOCATION
# =============================================================================
# The log goes ONLY to $env:ZertoOutputDir, the one writable path on the
# appliance. There is no writability probe and no fallback directory on purpose:
# a New-Item/Remove-Item probe fails there even though Out-File -Append works
# (see CHANGELOG 1.1 F7). On a manual run outside Zerto the variable is empty.
$OutputFile = if ([string]::IsNullOrEmpty($env:ZertoOutputDir)) {
    $null
} else {
    Join-Path $env:ZertoOutputDir "affinity_rule_post_script_log.txt"
}

# First line, written before the PowerCLI import, so a run is recorded even if
# a later step fails. The if only skips it on a manual run with no output dir.
if ($OutputFile) {
    "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [INFO] script started; operation=$env:ZertoOperation; logDir=$env:ZertoOutputDir" | Out-File -FilePath $OutputFile -Append
}

# =============================================================================
#  LOGGING HELPER
# =============================================================================
# Writes a timestamped line to the log file and to the screen. Levels: INFO
# (default), VERBOSE (only with -Verbose), WARN, ERROR. The appliance runs the
# script headless, so the log file is the source of truth.
# ERROR lines do NOT use the error stream on purpose: in a non-interactive run,
# writing to it can turn into a terminating error. They go to the information
# stream instead, which never throws.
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

    # Plain -Append, no guard: see OUTPUT LOCATION.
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
# Returns the names with repeats removed (ignoring case, first spelling kept)
# and logs a WARN for each one. A repeat inside one rule set is harmless.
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
# New-DrsClusterGroup cannot create an empty VM group, and Set-DrsClusterGroup
# -Add cannot fill an empty one on older PowerCLI, so both go through the raw
# vSphere API (see CHANGELOG 1.1 F2). The task is asynchronous: wait for it to
# finish before a rule refers to the group by name.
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
# Does all the work for one rule set and throws on any error that should fail
# it. $AllHosts and $AllVms are the lists fetched once per run. $Result is the
# summary record; the caller creates it first, so it keeps what was learned
# even if this function throws.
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
    # Exact match (-eq), not Get-VMHost -Name, so names with wildcard characters
    # ([ ] * ?) match literally. Every host must resolve, and all must share one
    # DRS cluster, because a host group and its rule live in one cluster.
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
    # A host in a cluster has that cluster as its parent. If a rule set host is
    # missing from this list, the parent data cannot be trusted, so the VM cluster
    # check is skipped with a WARN (vCenter still rejects a wrong-cluster VM).
    $clusterHostIds   = @($AllHosts | Where-Object { $_.ParentId -eq $cluster.Id } | ForEach-Object { $_.Id })
    $ruleHostsMissing = @($vmhosts | Where-Object { $clusterHostIds -notcontains $_.Id })
    $checkVmCluster   = ($ruleHostsMissing.Count -eq 0)
    if ($checkVmCluster) {
        Write-Log "$tag Cluster '$($cluster.Name)' has $($clusterHostIds.Count) host(s) in the inventory." "VERBOSE"
    } else {
        Write-Log "$tag Could not work out the hosts of cluster '$($cluster.Name)' from the host inventory; the VM cluster check is skipped for this rule set." "WARN"
    }

    # --- LOOK UP THE VM(S) (NON-FATAL: CONTINUE EVEN IF SOME ARE MISSING) ---
    # Exact match, so a name with wildcard characters cannot match other VMs.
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
        # Only add hosts that are not members yet, so a re-run adds nothing.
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
        # the empty-group path below is taken.
        $existingVmIds = @($vmGroup.Member | Where-Object { $null -ne $_ } | ForEach-Object { $_.Id })
        Write-Log "$tag VM group '$vmGroupName' already exists (members: $($existingVmIds.Count))."
        if ($foundVms.Count -gt 0) {
            # Idempotent add: only consider VMs that are not already members.
            $vmsToAdd = @($foundVms | Where-Object { $existingVmIds -notcontains $_.Id })
            $Result.AlreadyInGroup = $foundVms.Count - $vmsToAdd.Count
            if ($vmsToAdd.Count -eq 0) {
                Write-Log "$tag All resolved VM(s) already members of '$vmGroupName'; nothing to add."
            } elseif ($existingVmIds.Count -eq 0) {
                # Empty group: fill it through the raw vSphere API (see the
                # helpers above), which works on every PowerCLI version.
                Write-Log "$tag VM group '$vmGroupName' is empty; populating it via the vSphere API with $($vmsToAdd.Count) VM(s)."
                $moRefs = @($vmsToAdd | ForEach-Object { $_.ExtensionData.MoRef })
                $spec = New-ClusterVmGroupSpec -Name $vmGroupName -Operation "edit" -VmMoRefs $moRefs
                $clusterView = Get-View -Id $cluster.Id
                Invoke-ClusterReconfigAndWait -ClusterView $clusterView -Spec $spec -Description "Populate empty VM group '$vmGroupName'"
                $Result.Added = $vmsToAdd.Count
                Write-Log "$tag VM(s) added to group '$vmGroupName': $($vmsToAdd.Name -join ', ')" "VERBOSE"
            } else {
                # The group has members, so Set-DrsClusterGroup -Add is safe.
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
            $vmGroup = Get-DrsClusterGroup -Cluster $cluster -Name $vmGroupName -ErrorAction SilentlyContinue
            if (-not $vmGroup) {
                throw "Empty VM group '$vmGroupName' was reported created but could not be read back."
            }
            Write-Log "$tag Empty VM group '$vmGroupName' created." "VERBOSE"
        }
    }

    # --- STEP 3: VM-TO-HOST AFFINITY RULE (CREATED IF MISSING) ---
    # MustRunOn is a required rule: the VMs cannot run outside the host group.
    # For a preferential rule, change -Type to ShouldRunOn.
    Write-Log "$tag Checking for existing rule '$ruleName'..." "VERBOSE"
    $rule = Get-DrsVMHostRule -Cluster $cluster -Name $ruleName -ErrorAction SilentlyContinue
    if ($rule) {
        Write-Log "$tag Rule '$ruleName' already exists, leaving it in place."
        # The rule refers to the groups by name, so group changes apply without
        # touching it. It is not repaired: drift from the intended state is only
        # logged as a WARN, and never fails the rule set.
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

    # Set by the Test operation; the suffix is added in the config check below.
    $isTestRun = $false

    # STRICT ALLOWLIST: only these three run phases act. Every other value (any
    # rollback, test teardown, empty, or unknown) exits before connecting, so the
    # rule logic never runs during a rollback, even though a post-recovery script
    # also fires then.
    switch ($env:ZertoOperation) {
        "FailoverBeforeCommit" {
            Write-Log "Operation 'FailoverBeforeCommit' (Failover Live): proceeding with affinity rule creation." "VERBOSE"
        }
        "MoveBeforeCommit" {
            Write-Log "Operation 'MoveBeforeCommit' (Move): proceeding with affinity rule creation." "VERBOSE"
        }
        "Test" {
            $isTestRun = $true
            Write-Log "Operation 'Test' (Failover Test): ' - testing recovery' will be added to each rule set's VM names." "VERBOSE"
        }
        default {
            Write-Log "Operation '$operation' is not a run phase that should create the rule (rollback, test teardown, or unrecognized): no action taken. Exiting."
            # No action is a success, not a failure: exit 0 so Zerto does not
            # treat this run as a script failure.
            exit 0
        }
    }

    # --- SELECT THE SITE BASED ON THE RECOVERY TARGET VCENTER ---
    # $env:ZertoHypervisorManagerIP is the vCenter this operation recovers INTO,
    # so the same file on either ZVM picks the right site.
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

    $strVCenterIP = $site.VCenterIP
    $strVCUser    = $site.VCUser
    $strVCPw      = $site.VCPw
    Write-Log "Selected site: $($site.Name) (vCenter $strVCenterIP)"

    # --- CHECK THE SITE CONFIGURATION (BEFORE THE POWERCLI IMPORT) ---
    # Runs before the import and the connection, so a config mistake fails fast.
    # Only the selected site is checked. Every problem is logged, then one error
    # stops the run. Duplicate checks ignore case; the VM check uses the names
    # before the Test suffix.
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
    # Core has every cmdlet and VMware.Vim type this script uses and loads much
    # faster than the full VMware.PowerCLI suite (which matters with the pod's CPU
    # limit). The full suite is the fallback if Core is not available.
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
    # One host query and one VM query per run, shared by all rule sets.
    # @() keeps a single result an array, so .Count and filters work.
    Write-Log "Retrieving host inventory..." "VERBOSE"
    $allHosts = @(Get-VMHost -ErrorAction Stop)
    Write-Log "Inventory returned $($allHosts.Count) host(s)." "VERBOSE"
    Write-Log "Retrieving VM inventory..." "VERBOSE"
    $allVms = @(Get-VM -ErrorAction SilentlyContinue)
    Write-Log "Inventory returned $($allVms.Count) VM(s)." "VERBOSE"

    # --- RUN EACH RULE SET ---
    # Each rule set has its own try/catch, so one failure does not stop the next.
    # The record is created before the call, so it survives a throw.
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
    # Best-effort. The try/catch is needed: if the session is not found, this
    # throws even with SilentlyContinue, which would turn a good run into a
    # failure or hide the summary error below.
    try { Disconnect-VIServer -Server $strVCenterIP -Confirm:$false -ErrorAction SilentlyContinue | Out-Null } catch { }

    # One summary error, so the catch block's force evaluation sets the exit code.
    if ($failed.Count -gt 0) {
        throw "$($failed.Count) of $($results.Count) rule set(s) failed: $($failed.Name -join ', '). See the rule set ERROR lines and the summary above."
    }

    Write-Log " Completed: $(Get-Date)"
    exit 0
}
catch {
    # --- ERROR HANDLING ---
    # The one guarded log write in the script: a logging failure here must not
    # hide the real error or stop the force evaluation below.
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

    # Best-effort. The try/catch is needed: with no open session, this throws
    # even with SilentlyContinue, and the force evaluation would never run.
    try { Disconnect-VIServer -Server * -Confirm:$false -ErrorAction SilentlyContinue | Out-Null } catch { }

    # FORCE EVALUATION: exit 0 if EITHER $ForceContinueOnError (CONFIGURATION)
    # or $env:ZertoForce (set by Zerto per operation; False when unset) is True.
    # Otherwise exit 1.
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
