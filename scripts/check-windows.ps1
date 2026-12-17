[CmdletBinding()]
param([switch]$SkipBundle, [switch]$CI)

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$tests = 'apps/windows/Paste.Tests/Paste.Tests.csproj'
Push-Location -LiteralPath $root
try {
    cargo fmt --all -- --check
    if ($LASTEXITCODE -ne 0) { throw 'cargo fmt failed.' }
    cargo clippy --workspace --all-targets --locked -- -D warnings
    if ($LASTEXITCODE -ne 0) { throw 'cargo clippy failed.' }
    # Exercise search and the rest of the Rust workspace in the shipped profile.
    $cargoTestArgs = @('test', '--workspace', '--release', '--locked')
    if ($CI) {
        # Skip the 10k-item latency stress test on shared CI runners; keep it in local checks.
        $cargoTestArgs += @('--', '--skip', 'median_search_latency_in_ten_thousand_mixed_items')
    }
    cargo @cargoTestArgs
    if ($LASTEXITCODE -ne 0) { throw 'cargo test failed.' }
    dotnet build $tests -c Release -warnaserror
    if ($LASTEXITCODE -ne 0) { throw 'Windows build failed.' }
    $options = @('--screenshots', (Join-Path $root 'dist\windows-evidence'))
    if (-not $SkipBundle) {
        & (Join-Path $PSScriptRoot 'build-windows-app.ps1')
        $options += @('--bundle', (Join-Path $root 'dist\windows\Plio.exe'))
    }
    dotnet run --project $tests -c Release --no-build -- @options
    if ($LASTEXITCODE -ne 0) { throw 'Windows checks failed.' }
} finally {
    Pop-Location
}
