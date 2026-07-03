# =============================================================================
# ZERTO DIAGNOSTIC POST-RECOVERY SCRIPT: BASIC WRITE PROBE
# Standalone, no PowerCLI. Appends one timestamped line to basic_probe.txt in
# $env:ZertoOutputDir, proving a plain Out-File -Append there succeeds. No
# fallback and no try/catch: if ZertoOutputDir is empty this throws and writes
# nothing, which is itself a signal.
# =============================================================================
"probe $(Get-Date -Format o)" | Out-File -FilePath (Join-Path $env:ZertoOutputDir "basic_probe.txt") -Append
