#requires -Version 7.0
param(
    [ValidateSet('start','status','mail','stop','test-ai','verify-copy')][string]$Command = 'start',
    [string]$Email,
    [string]$ToolsRoot = 'D:\learning-planet-tools',
    [string]$NodeBinary = (Join-Path $env:USERPROFILE '.cache/codex-runtimes/codex-primary-runtime/dependencies/node/bin/node.exe'),
    [switch]$KeepData,
    [ValidateNotNullOrEmpty()][string]$TrialDirectory,
    [ValidateNotNullOrEmpty()][string]$CopyDirectory
)
$ErrorActionPreference = 'Stop'
$paths = @{
    POSTGREST_BIN = (Join-Path $ToolsRoot 'postgrest-16.2/postgrest.exe')
    GOTRUE_BIN = (Join-Path $ToolsRoot 'supabase-auth-source/auth-2.196.0/auth.exe')
    STORAGE_SOURCE = (Join-Path $ToolsRoot 'supabase-storage-source/storage-1.72.1')
    MINIO_BIN = (Join-Path $ToolsRoot 'minio-2025-09-07/minio.exe')
}
if (-not (Test-Path -LiteralPath $NodeBinary -PathType Leaf)) { throw 'Set -NodeBinary to Node24 or newer.' }
if ($Command -eq 'mail' -and -not $Email) { throw 'Specify -Email parent@example.test.' }
if ($KeepData -and $Command -ne 'start') { throw '-KeepData applies to the start command.' }
if ($PSBoundParameters.ContainsKey('TrialDirectory')) {
    if (-not $KeepData -and $Command -ne 'verify-copy') { throw '-TrialDirectory requires start -KeepData or verify-copy.' }
    if ([string]::IsNullOrWhiteSpace($TrialDirectory)) { throw '-TrialDirectory requires a directory path.' }
    $TrialDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($TrialDirectory)
}
if ($Command -eq 'verify-copy') {
    if ([string]::IsNullOrWhiteSpace($CopyDirectory)) { throw 'Specify -CopyDirectory for verify-copy.' }
    $CopyDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($CopyDirectory)
    if (-not $TrialDirectory) { $TrialDirectory = Join-Path (Split-Path -Parent $PSScriptRoot) '.learning-planet-trial' }
    & $NodeBinary (Join-Path $PSScriptRoot 'verify_trial_copy.mjs') $TrialDirectory $CopyDirectory
    exit $LASTEXITCODE
}
if ($PSBoundParameters.ContainsKey('CopyDirectory')) { throw '-CopyDirectory applies to verify-copy.' }
$previous = @{}
Push-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)
try {
    foreach ($name in $paths.Keys) {
        $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $paths[$name], 'Process')
        if ($Command -eq 'start' -and -not (Test-Path -LiteralPath $paths[$name])) { throw "Missing local service: $name. See docs/STORAGE_INTEGRATION.md." }
    }
    $arguments = @($Command)
    if ($Command -eq 'mail') { $arguments += $Email }
    if ($KeepData) { $arguments += '--keep-data' }
    if ($TrialDirectory) { $arguments += @('--trial-directory', $TrialDirectory) }
    if ($Command -eq 'test-ai') {
        & $NodeBinary scripts/test_ai_gateway_integration.mjs
    } else {
        & $NodeBinary scripts/local_backend.mjs @arguments
    }
    $resultCode = $LASTEXITCODE
} finally {
    foreach ($name in $previous.Keys) {
        if ($null -eq $previous[$name]) {
            Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
        } else {
            [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process')
        }
    }
    Pop-Location
}
exit $resultCode
