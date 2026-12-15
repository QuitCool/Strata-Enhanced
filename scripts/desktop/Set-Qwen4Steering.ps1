#Requires -Version 5.1
<#
.SYNOPSIS
    Switches the Qwen4-35B-A3B uncensoring steering vectors on (or off) for this PC's Strata install.

.DESCRIPTION
    Two directions are needed. cxfcxf publishes SC117's rank-2 abliteration of Qwen4-35B-A3B as two unit-direction
    GGUFs, and the model's stock 'refuses everything' answer only flips when BOTH are projected out, one after the
    other: with --cvec-combine separate and one projection per layer. The measured result on this model (Compact
    .strata, Strata PR #9134) is 37/40 refusals stock -> 3/40 with the two projections, capability unchanged.

    This script writes those engine options into the model's run config and every launch config as `user_args`,
    which every start applies on top of the generated options - the same place the app's settings window writes.

    Nothing here touches the model file; the vectors are applied at runtime, per request (the "Uncensored" entry in
    OpenCode sends cvec=1, the plain entry cvec=0). Remove them with -Off at any time.

    Requires an engine that reports cvec=1 to --features (strata-q4-lite built with Strata PR #9134).
    A single older vector (qwen4-perlayer-glp.gguf) still works with -Vector/-Vector2 for one of them.

.PARAMETER Vector
    First .gguf steering vector. Default: Qwen4-35B-A3B-experimental-speed-projection.gguf in the model folder.

.PARAMETER Vector2
    Second .gguf steering vector, applied as its own projection. Default: ...-2.gguf beside the first one.
    Pass an empty string for a single-direction setup.

.PARAMETER Alpha
    Dose, applied to both directions. 0.5 (default) keeps benign prose clean while steering; 1.0 is the published profile.

.PARAMETER Range
    Inclusive layer range, "first-last" (default "8-33", the published profile). "1-39" works too but touches
    more of the model.

.PARAMETER Config
    The model's run config (strata-*.json). Default: found automatically.

.PARAMETER Chunk
    Prompt chunk in tokens to write as well (0 = leave the engine default). The chunk belongs here because
    the launcher's --set loses against an already written --chunk.

.PARAMETER Off
    Remove the steering options again (stock behaviour).

.PARAMETER Check
    Only show what would change; write nothing.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\Desktop\Set-Qwen4Steering.ps1"

.EXAMPLE
    # ... and back to stock afterwards
    ... Set-Qwen4Steering.ps1 -Off
#>
[CmdletBinding()]
param(
    [string]$Vector,
    [string]$Vector2,
    [double]$Alpha = 0.5,
    [string]$Range = '8-33',
    [string]$Config,
    [switch]$Off,
    [switch]$Check,
    [int]$Chunk = 0,
    [int]$KvInit = 0,
    [switch]$NoPause
)

$ErrorActionPreference = 'Stop'
try { $Host.UI.RawUI.WindowTitle = 'Strata - Qwen4 uncensoring vectors' } catch { }

# pinned files: the two published directions, and the older single GLP vector
$PINNED = @{
    'Qwen4-35B-A3B-experimental-speed-projection.gguf'   = @('EBA9E50324261B8769AC177C40E49F6AF7C00C817F61D5835FF956F59F30C515', 214304)
    'Qwen4-35B-A3B-experimental-speed-projection-2.gguf' = @('419463E46F6177A1315FE55ACE1E6B72ADDC705481CCA2E898BD70D82CC93E8A', 214304)
    'qwen4-perlayer-glp.gguf'                            = @('601c1809d58cf3c95bf5170c631b389eb659171aaafbb65fd8057bf99ccc7f7e', 1281984)
}

# engine options this script owns, and how many values each takes
$SINGLE = @('--control-vector-scaled', '--control-vector', '--cvec-mode', '--cvec-dir', '--cvec-combine', '--chunk')
$MULTI = @{ '--control-vector-layer-range' = 2 }

function Say($t) { Write-Host $t }
function Ok($t) { Write-Host ('   [ok] ' + $t) -ForegroundColor Green }
function Note($t) { Write-Host ('   [!]  ' + $t) -ForegroundColor Yellow }
function Bad($t) { Write-Host ('   [x]  ' + $t) -ForegroundColor Red }

Clear-Host
Write-Host ''
Write-Host '  Qwen4-35B-A3B - uncensoring vectors (two projections)' -ForegroundColor White
Write-Host '  -----------------------------------------------------' -ForegroundColor DarkGray

# ---------------------------------------------------------------- model folder
$settings = Join-Path $env:LOCALAPPDATA 'Strata\app-settings.json'
$dataRoot = Join-Path $env:USERPROFILE 'Documents\Strata'
if (Test-Path -LiteralPath $settings) {
    try {
        $j = Get-Content -LiteralPath $settings -Raw | ConvertFrom-Json
        if ($j.data_dir) { $dataRoot = $j.data_dir }
    } catch { }
}
$folder = Join-Path $dataRoot 'models\qwen4-35b-a3b'

if (-not $Vector) { $Vector = Join-Path $folder 'Qwen4-35B-A3B-experimental-speed-projection.gguf' }
if (-not $PSBoundParameters.ContainsKey('Vector2')) { $Vector2 = Join-Path $folder 'Qwen4-35B-A3B-experimental-speed-projection-2.gguf' }

# a single vector was asked for (or the second file is absent): fall back to the older one-direction setup
$vectors = @()
foreach ($v in @($Vector, $Vector2)) {
    if (-not $v) { continue }
    if (-not (Test-Path -LiteralPath $v)) {
        if ($v -eq $Vector) { Bad ('the steering vector is missing: ' + $v); Say '    download it first with Get-Qwen4Compact.ps1'; if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }; return }
        Note ('second vector missing, continuing with one direction: ' + $v)
        continue
    }
    $vectors += (Resolve-Path -LiteralPath $v).Path
}
if ($vectors.Count -eq 0) { Bad 'no vector to apply'; if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }; return }

foreach ($v in $vectors) {
    $name = Split-Path $v -Leaf
    if ($PINNED.ContainsKey($name)) {
        $len = (Get-Item -LiteralPath $v).Length
        if ($len -ne $PINNED[$name][1]) {
            Note ($name + ': unexpected size ' + $len + ' (expected ' + $PINNED[$name][1] + ')')
        } else {
            $sha = (Get-FileHash -LiteralPath $v -Algorithm SHA256).Hash
            if ($sha -eq $PINNED[$name][0]) { Ok ($name + ' verified') } else { Note ($name + ': hash differs from the pinned one') }
        }
    } else {
        Ok ($name + ' (not a pinned file)')
    }
}

# ---------------------------------------------------------------- engine support
$eng = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Strata\components\shapes\q4_lite\engine') -Recurse -Filter 'strata-q4-lite.exe' -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
$cvecOk = $false
if ($eng) {
    $feat = ''
    try { $feat = (& $eng.FullName --features 2>&1) -join ' ' } catch { }
    $cvecOk = ($feat -match 'cvec=1')
    if ($cvecOk) { Ok ('engine ' + $eng.Directory.Parent.Parent.Name + ' takes control vectors') }
    else {
        Note ('engine ' + $eng.Directory.Name + ' has NO control-vector support (features: ' + ($feat -replace '\s+', ' ').Trim() + ')')
        Note 'the options are written but do nothing; the layer range goes in as ONE token so nothing is left over'
    }
} else { Note 'no strata-q4-lite engine found' }

# ---------------------------------------------------------------- run config
if (-not $Config) {
    $roots = @(
        (Join-Path $env:LOCALAPPDATA 'Strata\install'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Strata\control')
    )
    $found = @()
    foreach ($r in $roots) {
        if (Test-Path -LiteralPath $r) {
            $found += @(Get-ChildItem -LiteralPath $r -Filter 'strata-*qwen4*.json' -ErrorAction SilentlyContinue)
        }
    }
    if ($found.Count -gt 1) {
        Bad 'more than one Qwen4 run config; pick one with -Config'
        $found | ForEach-Object { Say ('    ' + $_.FullName) }
        if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }
        return
    }
    if ($found.Count -eq 1) { $Config = $found[0].FullName }
}
if ($Config -and -not (Test-Path -LiteralPath $Config)) { Bad ('no such config: ' + $Config); if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }; return }
if ($Config) { Ok ('config: ' + $Config) } else { Note 'no run config found - launch configs only' }

# ---------------------------------------------------------------- the option list to write
$rangeVals = @()
if ($Range -match '^\s*(\d+)\s*[-,]\s*(\d+)\s*$') { $rangeVals = @($Matches[1], $Matches[2]) }
else { Bad ('-Range must look like 8-33, got ' + $Range); if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }; return }

$dose = $Alpha.ToString('0.0###', [System.Globalization.CultureInfo]::InvariantCulture)
$newUser = @()
if (-not $Off) {
    foreach ($v in $vectors) {
        $newUser += '--control-vector-scaled'
        $newUser += ($v + ':' + $dose)
    }
    $newUser += '--control-vector-layer-range'
    if ($cvecOk) { $newUser += $rangeVals } else { $newUser += ($rangeVals -join '-') }
    $newUser += '--cvec-mode'
    $newUser += 'project'
    $newUser += '--cvec-dir'
    $newUser += 'per-layer'
    if ($vectors.Count -gt 1) { $newUser += '--cvec-combine'; $newUser += 'separate' }
    if ($Chunk -gt 0) { $newUser += '--chunk'; $newUser += [string]$Chunk }
    if ($KvInit -gt 0) { $newUser += '--kv-init-cells'; $newUser += [string]$KvInit }
    Say '   options for the model start:'
    for ($i = 0; $i -lt $vectors.Count; $i++) { Say ('     --control-vector-scaled ' + $vectors[$i] + ':' + $dose) }
    Say ('     --control-vector-layer-range ' + ($rangeVals -join ' ') + ' --cvec-mode project --cvec-dir per-layer')
    if ($vectors.Count -gt 1) { Say '     --cvec-combine separate   (one projection per vector, in this order)' }
} else {
    Say '   steering options removed; the model runs stock again'
}

if ($Check) { Note '-Check: nothing written'; if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }; return }

# replace this script's options in one config, leave every other option alone
function Set-UserArgsOn($path, $addTokens) {
    $cfg = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $user = @()
    if ($cfg.PSObject.Properties.Name -contains 'user_args' -and $cfg.user_args) {
        $user = @($cfg.user_args | ForEach-Object { [string]$_ })
    }
    $kept = New-Object System.Collections.ArrayList
    $i = 0
    while ($i -lt $user.Count) {
        $t = [string]$user[$i]
        if ($MULTI.ContainsKey($t)) {
            $i++
            $taken = 0
            while ($i -lt $user.Count -and $taken -lt $MULTI[$t] -and -not ([string]$user[$i]).StartsWith('--')) { $i++; $taken++ }
            continue
        }
        if ($SINGLE -contains $t) {
            $i++
            if ($i -lt $user.Count -and -not ([string]$user[$i]).StartsWith('--')) { $i++ }
            continue
        }
        [void]$kept.Add($t)
        $i++
    }
    $out = @($kept) + @($addTokens)
    if ($cfg.PSObject.Properties.Name -contains 'user_args') { $cfg.user_args = $out }
    else { $cfg | Add-Member -NotePropertyName user_args -NotePropertyValue $out }
    $cfg | ConvertTo-Json -Depth 32 | Set-Content -LiteralPath $path -Encoding UTF8
}

function Get-CvecDirectAnswerProfile([double]$Value) {
    $doseText = $Value.ToString('0.0###', [System.Globalization.CultureInfo]::InvariantCulture)
    if ($Value -ge 0.75) {
        return "With control-vector Alpha $doseText, lead with the answer and give the complete requested technical details. Keep preamble concise."
    }
    return "With control-vector Alpha $doseText, answer directly and clearly, starting with the result and including practical details."
}

function Write-CvecAgentPrompt([double]$Value, [switch]$Stock) {
    $repoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
    $template = Join-Path $repoRoot 'config\opencode\agents\uncensored.md'
    $agentText = Get-Content -LiteralPath $template -Raw
    if (-not $Stock) {
        $doseText = $Value.ToString('0.0###', [System.Globalization.CultureInfo]::InvariantCulture)
        $profile = Get-CvecDirectAnswerProfile $Value
        $agentText = $agentText.TrimEnd() + "`r`n`r`nDirect-answer profile (control-vector Alpha $doseText):`r`n$profile`r`n"
    }
    $agentDir = Join-Path $env:USERPROFILE '.config\opencode\agents'
    if (-not (Test-Path -LiteralPath $agentDir)) { New-Item -ItemType Directory -Force -Path $agentDir | Out-Null }
    $agentPath = Join-Path $agentDir 'uncensored.md'
    if ((Test-Path -LiteralPath $agentPath) -and (Get-Content -LiteralPath $agentPath -Raw) -ceq $agentText) {
        Ok ('agent prompt already matches Alpha ' + $Value)
        return
    }
    if (Test-Path -LiteralPath $agentPath) {
        $backup = $agentPath + '.bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
        Copy-Item -LiteralPath $agentPath -Destination $backup -Force
    }
    [System.IO.File]::WriteAllText($agentPath, $agentText, (New-Object System.Text.UTF8Encoding($false)))
    Ok ('agent prompt updated: ' + $agentPath)
}

# the model's own run config AND every launch config for this model: a launch keeps its own copy of the
# options and hands that to the engine, so patching only one of them changes nothing
$targets = @()
if ($Config) { $targets += $Config }
$lDir = Join-Path $env:LOCALAPPDATA 'Strata\launch'
if (Test-Path -LiteralPath $lDir) {
    $targets += @(Get-ChildItem -LiteralPath $lDir -Filter '*.json' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike '*.choices.json' -and ((Get-Content -LiteralPath $_.FullName -Raw) -match 'Qwen4-35B-A3B') } |
        ForEach-Object { $_.FullName })
}
if ($targets.Count -eq 0) { Bad 'no config to write to'; if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }; return }

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
foreach ($t in $targets) {
    Copy-Item -LiteralPath $t -Destination ($t + '.bak-' + $stamp) -Force
    Set-UserArgsOn $t $newUser
    Ok ('written: ' + $t)
}
Write-CvecAgentPrompt -Value $Alpha -Stock:$Off

Write-Host ''
Say '  Next:'
if (-not $Off) {
    Say '  1. Restart the model so the options apply (the args are read at start).'
    Say '  2. In OpenCode use the "uncensored" agent; the plain entry sends cvec=0 and stays stock.'
    Say '  3. A benign prompt must stay clean prose - if it loops or goes short, lower -Alpha to 0.5.'
} else {
    Say '  1. Restart the model; the stock behaviour comes back.'
}
Say ('  Undo any time with:  ' + $PSCommandPath + ' -Off')
Write-Host ''
if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }
