# =============================================================================
# ZERTO DIAGNOSTIC POST-RECOVERY SCRIPT: ENVIRONMENT PROBE
# Standalone, no PowerCLI. Writes the environment log FIRST (before anything
# else), then runs the rest of the work inside try/catch and appends any caught
# exception to the same file. Always exits 0.
# =============================================================================
$dir = $env:ZertoOutputDir
if ([string]::IsNullOrEmpty($dir)) { $dir = (Get-Location).Path }
$outFile = Join-Path $dir "env_probe.txt"

# 1) Write the log FIRST. No -Append: this establishes the file.
@(
    "ZertoOutputDir=[$env:ZertoOutputDir]"
    "ZertoWorkingDir=[$env:ZertoWorkingDir]"
    "ZertoOperation=[$env:ZertoOperation]"
    "PWD=[$((Get-Location).Path)]"
    "PSScriptRoot=[$PSScriptRoot]"
    "ResolvedDirUsed=[$dir]"
    "Timestamp=[$(Get-Date -Format o)]"
) | Out-File -FilePath $outFile

# 2) Then do the rest of the work; append any caught exception to the same file.
try {
    # (further probe work goes here)
} catch {
    "EXCEPTION=[$($_.Exception.Message)]" | Out-File -FilePath $outFile -Append
    "STACK=[$($_.ScriptStackTrace)]"      | Out-File -FilePath $outFile -Append
}

exit 0
