#Requires -Version 5.1
<#
.SYNOPSIS
    Puts the locally built q4_lite engine back if an update or reinstall replaced it.

.DESCRIPTION
    The engine on this PC is a local build (Strata PR #9134: control vectors on strata-q4-lite). Anything that
    refreshes the engine component - `strata update`, a reinstall, "repair" in the app - replaces the binary
    with the signed stock one and resets the component manifest, which silently removes the "Uncensored"
    behaviour. This script restores the kept build, the manifest entry and the registration, and checks the
    installed Strata control still passes the flags through.

    It prints what it found and does nothing when everything is already in place. Start-Qwen4-OpenCode.ps1
    calls it before every start.
#>
param([switch]$Quiet)

$ErrorActionPreference = 'Continue'
$store = Join-Path $env:LOCALAPPDATA 'Strata\local-engine'
$built = Join-Path $store 'strata-q4-lite.exe'
$engDir = Join-Path $env:LOCALAPPDATA 'Strata\components\shapes\q4_lite\engine\0.1.79-windows-x86_64-cuda-cuda13'
$target = Join-Path $engDir 'strata-q4-lite.exe'
$man = Join-Path $engDir 'engine-component.json'
$control = Join-Path $env:LOCALAPPDATA 'Programs\Strata\control'
$strata = Join-Path $control 'bin\strata.cmd'

function Say($t) { if (-not $Quiet) { Write-Host ('   ' + $t) } }

if (-not (Test-Path -LiteralPath $built)) {
    Say ('no kept build at ' + $built + ' - build it with strata-cvec-build.cmd, then install it')
    exit 1
}

# 1. the engine binary
$ok = $false
if (Test-Path -LiteralPath $target) {
    try { $ok = (((& $target --features 2>&1) -join ' ') -match 'cvec=1') } catch { }
}
if ($ok) {
    Say 'engine: control vectors still supported'
} else {
    Say 'engine: replaced by a stock build - restoring the local one'
    & $strata launch --stop --port 8080 2>&1 | Out-Null
    Start-Sleep -Seconds 3
    Get-CimInstance Win32_Process -Filter "Name='strata-q4-lite.exe'" | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Copy-Item -LiteralPath $built -Destination $target -Force
    $dll = Join-Path $store 'cudart64_13.dll'
    if ((Test-Path $dll) -and -not (Test-Path (Join-Path $engDir 'cudart64_13.dll'))) { Copy-Item $dll $engDir -Force }
    Say ('restored ' + $target)
}

# 2. the component manifest has to describe this file, and say it is local
if (Test-Path -LiteralPath $man) {
    $j = Get-Content -LiteralPath $man -Raw | ConvertFrom-Json
    $sha = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLower()
    $size = (Get-Item -LiteralPath $target).Length
    $entry = $j.files | Where-Object { $_.path -eq 'strata-q4-lite.exe' }
    $need = $false
    if (-not $entry) { $need = $true }
    elseif ($entry.bytes -ne $size -or $entry.sha256 -ne $sha) { $need = $true }
    if ($need) {
        if ($entry) { $entry.bytes = $size; $entry.sha256 = $sha }
        else { $j.files += [pscustomobject]@{ path = 'strata-q4-lite.exe'; sha256 = $sha; bytes = $size } }
        $j.build_id = 'local:pr9134-q4lite-cvec'
        $j | Add-Member -Force -NotePropertyName signature -NotePropertyValue $null
        $j | Add-Member -Force -NotePropertyName local -NotePropertyValue $true
        $j | Add-Member -Force -NotePropertyName notes -NotePropertyValue 'built on this computer from Strata PR #9134; unsigned'
        [System.IO.File]::WriteAllText($man, ($j | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        Say 'manifest: updated to the local build'
        & $strata components use '0.1.79-windows-x86_64-cuda-cuda13' 2>&1 | Out-Null
        Say 'registration: local build selected again'
    } else {
        Say 'manifest: already correct'
    }
} else {
    Say ('manifest missing: ' + $man)
}

# 3. the control has to keep passing the flags on and the Qwen4 server patches (patched 0.1.80)
$fam = Join-Path $control 'strata_control\qwen4_family.py'
$srv = Join-Path $control 'serve\server.py'
$dia = Join-Path $control 'serve\qwen4_dialect.py'
$fro = Join-Path $control 'serve\frontend.py'
$famOk = (Test-Path $fam) -and (Select-String -Path $fam -Pattern 'STRATA_CVEC_FLAGS' -Quiet)
$srvOk = (Test-Path $srv) -and (Select-String -Path $srv -Pattern 'Qwen4: break repeated-thinking loops' -Quiet) `
    -and (Select-String -Path $srv -Pattern '\[strata\] prefill: \{read_done:,\} / \{read_total:,\} new tokens' -Quiet) `
    -and (Select-String -Path $srv -Pattern 'class Q4SDiag' -Quiet) `
    -and (Select-String -Path $srv -Pattern 'def _q4s_resume_ids' -Quiet)
$diaOk = (Test-Path $dia) -and (Select-String -Path $dia -Pattern 'def splice_resident_why' -Quiet) `
    -and (Select-String -Path $dia -Pattern '^REASONING_WRAP_UP' -Quiet)
$froOk = (Test-Path $fro) -and (Select-String -Path $fro -Pattern 'preserve_thinking' -Quiet)
if ($famOk -and $srvOk -and $diaOk -and $froOk) {
    Say 'control: patched, control vectors + Qwen4 reuse/checkpoint/loop/speed patches active'
} else {
    $ver = (Get-Content (Join-Path $control 'VERSION') -ErrorAction SilentlyContinue) -join ''
    $kept = Join-Path $store 'control'
    if ($ver -eq '0.1.80' -and (Test-Path $kept)) {
        Say ('control: patch missing (family=' + [bool]$famOk + ', server=' + [bool]$srvOk + ', dialect=' + [bool]$diaOk + ', frontend=' + [bool]$froOk + '), restoring the kept 0.1.80 files')
        foreach ($rel in @('serve\qwen4_kind.py', 'serve\qwen4_dialect.py', 'serve\frontend.py', 'serve\server.py', 'strata_control\qwen4_family.py', 'strata_control\user_args.py')) {
            $src = Join-Path $kept $rel
            if (Test-Path $src) { Copy-Item $src (Join-Path $control $rel) -Force }
        }
        Say 'control: restored'
    } else {
        Say ('control: patch gone and the version is ' + $ver + ' - re-apply the hunks from Q4CVEC-BUILD-NOTES.md')
    }
}

Say 'ready'
