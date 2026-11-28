param(
    [ValidateSet('debug', 'release')]
    [string] $Configuration = 'debug'
)

$ErrorActionPreference = 'Stop'
$repositoryRoot = Split-Path -Parent $PSScriptRoot
$executable = Join-Path $repositoryRoot ".build/$Configuration/ZoomItMacSelfTest"
if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) {
    throw "Self-test executable not found: $executable. Run swift build -c $Configuration first."
}
& $executable
if ($LASTEXITCODE -ne 0) {
    throw "ZoomItMacSelfTest failed with exit code $LASTEXITCODE."
}
