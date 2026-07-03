# =============================================================================
# ZERTO DIAGNOSTIC POST-RECOVERY SCRIPT: FILESYSTEM WRITABILITY SCAN
# -----------------------------------------------------------------------------
# Standalone, no PowerCLI. Walks the filesystem from / downward and reports
# which directories are actually writable, using an APPEND test (the same
# operation the real logging uses) rather than a create-then-delete probe,
# because create/delete can be blocked on this locked pod even where append
# succeeds.
#
# The scan writes its findings to writability_scan.txt in $env:ZertoOutputDir,
# the one location already confirmed writable. Console output is useless here
# (the script runs non-interactively), so the report file is the only signal.
#
# For each directory tested it records WRITABLE or blocked-with-reason. To keep
# runtime bounded on a large filesystem, the walk is depth-limited and skips the
# usual noisy pseudo-filesystems (/proc, /sys, /dev, etc.).
#
# Never throws; always exits 0 so it cannot affect a recovery operation.
# =============================================================================

# --- REPORT DESTINATION (the known-writable output directory) ---
$reportDir = $env:ZertoOutputDir
if ([string]::IsNullOrEmpty($reportDir)) { $reportDir = (Get-Location).Path }
$reportFile = Join-Path $reportDir "writability_scan.txt"

# --- SETTINGS ---
$maxDepth   = 4          # how many levels below / to descend
$rootPath   = "/"        # start of the walk
# Pseudo-filesystems and noise to skip (also skips anything under them).
$skipPaths  = @("/proc", "/sys", "/dev", "/run", "/snap")

# --- HELPERS ---
function Test-AppendWritable {
    # Returns $true if a line can be APPENDED to a probe file in $Path, matching
    # how the real script logs. Cleans up the probe file on a best-effort basis.
    param([string]$Path)
    $probe = Join-Path $Path (".zws_" + [System.IO.Path]::GetRandomFileName())
    try {
        "writability probe $(Get-Date -Format o)" | Out-File -FilePath $probe -Append -ErrorAction Stop
        # Best-effort cleanup; failure to remove does not change the result.
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return @{ Writable = $true; Reason = "" }
    } catch {
        return @{ Writable = $false; Reason = $_.Exception.Message }
    }
}

function Test-Skipped {
    param([string]$Path)
    foreach ($s in $skipPaths) {
        if ($Path -eq $s -or $Path.StartsWith($s + "/")) { return $true }
    }
    return $false
}

# --- SCAN ---
$results = New-Object System.Collections.Generic.List[string]
$results.Add("=== ZERTO FILESYSTEM WRITABILITY SCAN ===")
$results.Add("Timestamp:       $(Get-Date -Format o)")
$results.Add("ZertoOutputDir:  [$env:ZertoOutputDir]")
$results.Add("ZertoWorkingDir: [$env:ZertoWorkingDir]")
$results.Add("PWD:             [$((Get-Location).Path)]")
$results.Add("Root:            $rootPath   MaxDepth: $maxDepth")
$results.Add("Skipping:        $($skipPaths -join ', ')")
$results.Add("Test method:     Out-File -Append (matches real logging)")
$results.Add("")
$results.Add("RESULT   DEPTH  PATH   (reason if blocked)")
$results.Add("------   -----  ----")

$writableCount = 0
$testedCount   = 0

# Breadth-first walk with a manual queue so we can cap depth and skip noise.
$queue = New-Object System.Collections.Generic.Queue[object]
$queue.Enqueue(@{ Path = $rootPath; Depth = 0 })

while ($queue.Count -gt 0) {
    $node  = $queue.Dequeue()
    $path  = $node.Path
    $depth = $node.Depth

    if (Test-Skipped $path) { continue }

    # Test this directory.
    $testedCount++
    $probe = Test-AppendWritable $path
    if ($probe.Writable) {
        $writableCount++
        $results.Add(("WRITABLE {0,5}  {1}" -f $depth, $path))
    } else {
        $results.Add(("blocked  {0,5}  {1}   ({2})" -f $depth, $path, $probe.Reason))
    }

    # Descend if we have not hit the depth cap.
    if ($depth -lt $maxDepth) {
        try {
            $children = Get-ChildItem -LiteralPath $path -Directory -Force -ErrorAction Stop
            foreach ($child in $children) {
                $queue.Enqueue(@{ Path = $child.FullName; Depth = $depth + 1 })
            }
        } catch {
            $results.Add(("         {0,5}  {1}   (cannot list children: {2})" -f $depth, $path, $_.Exception.Message))
        }
    }
}

$results.Add("")
$results.Add("=== SUMMARY ===")
$results.Add("Directories tested:   $testedCount")
$results.Add("Directories writable: $writableCount")
$results.Add("")
$results.Add("Writable directories only:")
# Re-list just the writable ones for quick scanning at the bottom.
foreach ($line in $results.ToArray()) {
    if ($line -like "WRITABLE*") { $results.Add("  " + $line) }
}

# --- WRITE THE REPORT (best-effort; never throw) ---
try {
    $results -join [System.Environment]::NewLine |
        Out-File -FilePath $reportFile -Append -ErrorAction Stop
} catch {
    # If even the report cannot be written, there is nothing observable we can do
    # in a non-interactive context. Swallow and exit cleanly.
}

exit 0
