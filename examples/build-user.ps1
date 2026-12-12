param(
    [string]$Zig = "zig",
    [string]$Output = (Join-Path $PSScriptRoot "..\build\hello.elf")
)

$ErrorActionPreference = "Stop"
$Output = [System.IO.Path]::GetFullPath($Output)
$OutputDirectory = Split-Path -Parent $Output
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null

& $Zig build-exe (Join-Path $PSScriptRoot "hello.S") `
    -target x86_64-freestanding-none -O ReleaseSmall -fstrip -fentry=_start `
    ("-T" + (Join-Path $PSScriptRoot "user.ld")) `
    ("-femit-bin=" + $Output)
if ($LASTEXITCODE -ne 0) { throw "Could not build the user-mode ELF example." }
Write-Host "Built $Output"
