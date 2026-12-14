#Requires -Version 5.1
<#
.SYNOPSIS
    Downloads the Qwen4-35B-A3B "Compact" pack for Strata, into the folder Strata scans.

.DESCRIPTION
    Strata (desktop app) keeps models in  <data_dir>\models\<family>  and checks every file by exact
    size and SHA-256. This script downloads those files straight from the Strata model repo into
    ...\Strata\models\qwen4-35b-a3b, so the app finds them as an installed model ("Use model files I
    already have") instead of fetching them itself.

    Every file is fetched with resumable curl, hashed, and only then moved into place. A Hugging Face
    token (optional) is sent as a header file, never on the command line and never printed.

    What it fetches by default (28.0 GB):
        Qwen4-35B-A3B-Compact.strata   15.3 GB   the Compact pack (v3, QAT)
        Qwen4-35B-A3B-PLE-Q4.gguf      11.5 GB   the lookup table every pack needs (stays on the SSD)
        Qwen4-35B-A3B-MTP.strata        0.38 GB  draft layer, makes answers faster
        Qwen4-35B-A3B-Vision.strata     0.89 GB  picture reader
        tokenizer\*.json / *.jinja         13 MB  tokenizer + chat template
    The v2 pack (11.5 GB) is the older Compact: less to fetch and the faster of the two on a 12 GB card.
    -Pack v2 selects it. Strata accepts either one under the same file name.

.PARAMETER Pack
    v3 (default, the build Strata pins as current) or v2 (smaller fetch, faster on a 12 GB card).

.PARAMETER DataDir
    Strata's data folder. Default: read from %LOCALAPPDATA%\Strata\app-settings.json,
    else ...\Documents\Strata.

.PARAMETER Token
    Hugging Face access token. Default: $env:HF_TOKEN, $env:HUGGING_FACE_HUB_TOKEN, or
    %USERPROFILE%\.cache\huggingface\token. An anonymous download also works; the token only lifts
    rate limits, so it is optional.

.PARAMETER SaveToken
    Store the token you passed (or the one already in the environment) in
    %USERPROFILE%\.cache\huggingface\token, the standard place the Hugging Face tools read it from,
    so later runs need no -Token.

.PARAMETER SkipDrafter
    Do not download the MTP draft layer (answers a bit slower, saves 0.38 GB).

.PARAMETER SkipVision
    Do not download the picture reader (the model then cannot read images, saves 0.89 GB).

.PARAMETER NoVerify
    Skip the SHA-256 check. Not recommended: Strata re-downloads any file whose hash is wrong.

.PARAMETER WithSteering
    Also fetch qwen4-perlayer-glp.gguf from msuiche/qwen4-cyber - a GLP projection steering vector that
    removes the model's refusal direction (its card measures refusal 0/32 -> 32/32 at alpha 1.0). The repo
    is gated, so this one needs the token. The vector only does anything once the engine is started with
    the cvec flags: run Set-Qwen4Steering.ps1 after the download.

.PARAMETER Source
    auto (default: Hugging Face, then the ModelScope mirror), huggingface, or modelscope.

.PARAMETER NewWindow
    Re-open the script in its own visible PowerShell window (it does that by itself when it is not
    started from a console window).

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\Desktop\Get-Qwen4Compact.ps1" -Token hf_xxx -SaveToken

.EXAMPLE
    # the smaller v2 pack for the 12 GB card, no token
    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\Desktop\Get-Qwen4Compact.ps1" -Pack v2
#>
[CmdletBinding()]
param(
    [ValidateSet('v3', 'v2')]
    [string]$Pack = 'v3',

    [string]$DataDir,

    [string]$Token,
    [switch]$SaveToken,

    [switch]$SkipDrafter,
    [switch]$SkipVision,
    [switch]$NoVerify,
    [switch]$WithSteering,

    [ValidateSet('auto', 'huggingface', 'modelscope')]
    [string]$Source = 'auto',

    [switch]$NewWindow
)

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$TOKEN_FILE = Join-Path $env:USERPROFILE '.cache\huggingface\token'

function Get-HfToken($given) {
    if ($given) { return $given.Trim() }
    foreach ($name in @('HF_TOKEN', 'HUGGING_FACE_HUB_TOKEN')) {
        $v = [Environment]::GetEnvironmentVariable($name)
        if ($v) { return $v.Trim() }
    }
    if (Test-Path -LiteralPath $TOKEN_FILE) {
        $v = (Get-Content -LiteralPath $TOKEN_FILE -Raw)
        if ($v) { return $v.Trim() }
    }
    return $null
}

$hfToken = Get-HfToken $Token

# ---------------------------------------------------------------- visible window
# The download must be watchable: if this script is not running in a real console window
# (double-clicked, started hidden, or through a host such as an IDE), re-open it in one.
# The token travels to the child through the environment, so it never appears in a command line.
$inConsole = ($Host.Name -eq 'ConsoleHost')
try { if ([Console]::IsOutputRedirected) { $inConsole = $false } } catch { $inConsole = $false }

if ($NewWindow -or -not $inConsole) {
    if ($hfToken) { $env:HF_TOKEN = $hfToken }
    $childArgs = @('-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'), '-Pack', $Pack, '-Source', $Source)
    if ($DataDir) { $childArgs += @('-DataDir', ('"' + $DataDir + '"')) }
    if ($SkipDrafter) { $childArgs += '-SkipDrafter' }
    if ($SkipVision) { $childArgs += '-SkipVision' }
    if ($NoVerify) { $childArgs += '-NoVerify' }
    if ($SaveToken) { $childArgs += '-SaveToken' }
    Write-Host 'Opening a visible PowerShell window so you can watch the download...'
    Start-Process -FilePath 'powershell.exe' -ArgumentList $childArgs | Out-Null
    return
}

try { $Host.UI.RawUI.WindowTitle = 'Strata - Qwen4-35B-A3B Compact download' } catch { }

function Write-Head($text) { Write-Host ''; Write-Host ('== ' + $text) -ForegroundColor Cyan }
function Write-Ok($text) { Write-Host ('   [ok] ' + $text) -ForegroundColor Green }
function Write-Info($text) { Write-Host ('        ' + $text) -ForegroundColor Gray }
function Write-Note($text) { Write-Host ('   [!]  ' + $text) -ForegroundColor Yellow }
function Write-Bad($text) { Write-Host ('   [x]  ' + $text) -ForegroundColor Red }

function Format-Gb([double]$bytes) { return ('{0:N2} GB' -f ($bytes / 1GB)) }
function Format-Secs([double]$secs) {
    if ($secs -lt 60) { return ('{0:N0}s' -f $secs) }
    if ($secs -lt 3600) { return ('{0:N0}m {1:N0}s' -f [math]::Floor($secs / 60), ($secs % 60)) }
    return ('{0:N0}h {1:N0}m' -f [math]::Floor($secs / 3600), [math]::Floor(($secs % 3600) / 60))
}

# ---------------------------------------------------------------- Strata's data folder
function Get-StrataDataDir {
    if ($DataDir) {
        if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Force -Path $DataDir | Out-Null }
        return (Resolve-Path -LiteralPath $DataDir).Path
    }
    $settings = Join-Path $env:LOCALAPPDATA 'Strata\app-settings.json'
    if (Test-Path -LiteralPath $settings) {
        try {
            $json = Get-Content -LiteralPath $settings -Raw | ConvertFrom-Json
            if ($json.data_dir -and (Test-Path -LiteralPath $json.data_dir)) { return $json.data_dir }
        } catch { }
    }
    return (Join-Path $env:USERPROFILE 'Documents\Strata')
}

# ---------------------------------------------------------------- what to fetch
# Sizes and SHA-256 are the pins inside the installed Strata Control
# (strata_control\qwen4_family.py: FILES / FILES_V2 / REMOTE_NAMES / TOKENIZER_FILES).
$BASE_HF = 'https://huggingface.co/strata-engine/Qwen4-35B-A3B-Strata/resolve/main'
$BASE_MS = 'https://www.modelscope.cn/models/strata-engine/Qwen4-35B-A3B-Strata/resolve/master'
# not part of the pack: a runtime GLP steering vector from msuiche/qwen4-cyber (gated repo, token needed)
$BASE_GLP = 'https://huggingface.co/msuiche/qwen4-cyber/resolve/main'

function New-PlanItem($local, $remote, $bytes, $sha, $role, $subdir, $base) {
    return [pscustomobject]@{
        Local  = $local
        Remote = $remote
        Bytes  = [long]$bytes
        Sha    = $sha
        Role   = $role
        Subdir = $subdir
        Base   = $base
    }
}

$plan = @()
if ($Pack -eq 'v2') {
    $plan += New-PlanItem 'Qwen4-35B-A3B-Compact.strata' 'Qwen4-35B-A3B-Compact.strata' 11489329152 '57bd0ebba1813cbbc0677803fe63ea35a09bb6131273da765a8a2dde979a4829' 'Compact pack, v2' ''
} else {
    $plan += New-PlanItem 'Qwen4-35B-A3B-Compact.strata' 'Qwen4-35B-A3B-Compact-v3.strata' 15262613504 '8719b8a8062958b26345759020c6f72317ef1a1acd83df2387ca032cf226cbf7' 'Compact pack, v3 QAT' ''
}
$plan += New-PlanItem 'Qwen4-35B-A3B-PLE-Q4.gguf' 'Qwen4-35B-A3B-PLE-Q4.gguf' 11520226288 '2d98fe1c307fa80497dfc5e10ac47afddee0154a210f420431fe51831cda2c60' 'lookup table (every pack needs it)' ''
if (-not $SkipDrafter) {
    $plan += New-PlanItem 'Qwen4-35B-A3B-MTP.strata' 'Qwen4-35B-A3B-MTP-ptq-e45bb9529f2e.strata' 375226368 '33251c4b0d37c7f1daae070c85d27636310a097a7353f5595f6e9114a4632248' 'draft layer, faster answers' ''
}
if (-not $SkipVision) {
    $plan += New-PlanItem 'Qwen4-35B-A3B-Vision.strata' 'Qwen4-35B-A3B-Vision.strata' 893190144 '950cf1924f70cc7022d77a8608e2530441c877c4668095571392ded39f2005b0' 'picture reader' ''
}
$plan += New-PlanItem 'tokenizer\tokenizer.json' 'tokenizer.json' 13305274 'acfb8b5f1aefe5b6705cb33f4bd82e0525efcd6c26658f26a15397696983262e' 'tokenizer' 'tokenizer'
$plan += New-PlanItem 'tokenizer\tokenizer_config.json' 'tokenizer_config.json' 8645 '316eca8075beddb07a7b31357de252d0a208b9e550d44ec723459e46c8dafda9' 'tokenizer config' 'tokenizer'
$plan += New-PlanItem 'tokenizer\chat_template.jinja' 'chat_template.jinja' 11897 '33d8fe1cbc49b3320af4afe54b00b9cb14dbf26745e2284fa601bbf46eb958e0' 'chat template' 'tokenizer'
$plan += New-PlanItem 'tokenizer\generation_config.json' 'generation_config.json' 201 'fd7aeda4b1c5c23c80381ab32a06bde66a1da9a0266a3ae75eff7395c83a09fc' 'generation config' 'tokenizer'

# Optional: the qwen4-cyber GLP steering vector (39 per-layer projection directions, refusal 0/32 -> 32/32).
# It is not needed to run the model - the engine only uses it when it is started with the cvec flags,
# see Set-Qwen4Steering.ps1. The repo is gated, so this file needs the token.
if ($WithSteering) {
    if ($hfToken) {
        $plan += New-PlanItem 'qwen4-perlayer-glp.gguf' 'qwen4-perlayer-glp.gguf' 1281984 '601c1809d58cf3c95bf5170c631b389eb659171aaafbb65fd8057bf99ccc7f7e' 'cyber + uncensored steering (GLP)' '' $BASE_GLP
    } else {
        Write-Note '-WithSteering needs a Hugging Face token (msuiche/qwen4-cyber is a gated repo); the steering file is skipped'
    }
}

# ---------------------------------------------------------------- curl
$curl = (Get-Command curl.exe -ErrorAction SilentlyContinue)
if (-not $curl) {
    Write-Bad 'curl.exe was not found. It ships with Windows 10 1803 and newer.'
    Read-Host 'Press Enter to close' | Out-Null
    return
}

# ---------------------------------------------------------------- token (checked, never printed)
$authHeaderFile = $null
if ($hfToken) {
    Write-Head 'Hugging Face token'
    try {
        $who = Invoke-RestMethod -Uri 'https://huggingface.co/api/whoami-v2' -TimeoutSec 30 -Headers @{ Authorization = ('Bearer ' + $hfToken) }
        Write-Ok ('accepted for "' + $who.name + '" - downloads will use it')
        $authHeaderFile = Join-Path $env:TEMP ('hf-auth-' + [guid]::NewGuid().ToString('N') + '.hdr')
        Set-Content -LiteralPath $authHeaderFile -Value ('Authorization: Bearer ' + $hfToken) -Encoding ASCII
        if ($SaveToken) {
            $cacheDir = Split-Path -Parent $TOKEN_FILE
            if (-not (Test-Path -LiteralPath $cacheDir)) { New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null }
            Set-Content -LiteralPath $TOKEN_FILE -Value $hfToken -Encoding ASCII -NoNewline
            Write-Ok ('saved to ' + $TOKEN_FILE + ' for later runs')
        }
    } catch {
        Write-Note 'the token was not accepted; downloading anonymously instead'
        $hfToken = $null
    }
} else {
    Write-Head 'Hugging Face token'
    Write-Info 'none given - downloading anonymously (this works; a token only lifts rate limits)'
}

# ---------------------------------------------------------------- sources, in order
$bases = @()
switch ($Source) {
    'huggingface' { $bases = @([pscustomobject]@{ Base = $BASE_HF; Auth = $true }) }
    'modelscope'  { $bases = @([pscustomobject]@{ Base = $BASE_MS; Auth = $false }) }
    default {
        $bases = @(
            [pscustomobject]@{ Base = $BASE_HF; Auth = $true },
            [pscustomobject]@{ Base = $BASE_MS; Auth = $false }
        )
    }
}

function Get-Url($base, $item) {
    if ($item.Subdir) { return ($base + '/' + $item.Subdir + '/' + $item.Remote) }
    return ($base + '/' + $item.Remote)
}

# ---------------------------------------------------------------- one download
function Invoke-Fetch($url, $part, $withAuth, $resume) {
    $a = @('--fail', '--location', '--retry', '5', '--retry-delay', '5', '--progress-bar', '--output', $part)
    if ($withAuth -and $authHeaderFile) { $a += @('--header', ('@' + $authHeaderFile)) }
    if ($resume) { $a += @('--continue-at', '-') }
    $a += $url
    & $curl.Source @a
    return $LASTEXITCODE
}

function Get-OneFile($item, $folder, $bases) {
    $target = Join-Path $folder $item.Local
    $part = $target + '.part'
    $parent = Split-Path -Parent $target
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }

    # Already here and complete? Check the hash before trusting it.
    if ((Test-Path -LiteralPath $target) -and ((Get-Item -LiteralPath $target).Length -eq $item.Bytes)) {
        if ($NoVerify) { Write-Ok ($item.Local + ' is already here (size ok, hash not checked)'); return $true }
        Write-Host ('   checking ' + $item.Local + ' (SHA-256 over ' + (Format-Gb $item.Bytes) + ', takes a moment) ...')
        $have = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
        if ($have -eq $item.Sha) { Write-Ok ($item.Local + ' is already here and verified'); return $true }
        Write-Note ($item.Local + ' has the wrong contents; downloading it again')
        Remove-Item -LiteralPath $target -Force
    }

    $started = Get-Date
    $ok = $false

    # a file from another repo brings its own base
    $itemSources = $bases
    if ($item.Base) { $itemSources = @([pscustomobject]@{ Base = $item.Base; Auth = $true }) }

    foreach ($source in $itemSources) {
        $url = Get-Url $source.Base $item
        $modes = @()
        if ($source.Auth -and $authHeaderFile) { $modes += 'with your token' }
        $modes += 'anonymously'

        foreach ($mode in $modes) {
            $withAuth = ($mode -eq 'with your token')
            Write-Info ('from ' + $source.Base + ' (' + $mode + ')')
            $code = Invoke-Fetch $url $part $withAuth $true
            if ($code -eq 33) {
                # the host refused a ranged request: start this file over
                if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force }
                $code = Invoke-Fetch $url $part $withAuth $false
            }
            if ($code -eq 0 -and (Test-Path -LiteralPath $part) -and ((Get-Item -LiteralPath $part).Length -eq $item.Bytes)) {
                $ok = $true
                break
            }
            if ($code -ne 0) {
                Write-Note ('stopped there (curl exit ' + $code + ')')
            } else {
                Write-Note 'downloaded size does not match the expected size'
            }
        }
        if ($ok) { break }
    }

    if (-not $ok) {
        Write-Bad ($item.Local + ' could not be downloaded')
        return $false
    }

    if (-not $NoVerify) {
        Write-Host ('   verifying SHA-256 of ' + $item.Local + ' ...')
        $hash = (Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash
        if ($hash -ne $item.Sha) {
            Write-Bad ($item.Local + ' arrived with the wrong SHA-256 and was dropped:')
            Write-Info ('expected ' + $item.Sha)
            Write-Info ('     got ' + $hash)
            Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
            return $false
        }
    }

    Move-Item -LiteralPath $part -Destination $target -Force
    $secs = ((Get-Date) - $started).TotalSeconds
    if ($secs -lt 1) { $secs = 1 }
    $mbps = ($item.Bytes / 1MB) / $secs
    Write-Ok ($item.Local + ' - ' + (Format-Gb $item.Bytes) + ' in ' + (Format-Secs $secs) + ' (' + ('{0:N1}' -f $mbps) + ' MB/s)')
    return $true
}

# ---------------------------------------------------------------- run
Clear-Host
Write-Host ''
Write-Host '  Strata - Qwen4-35B-A3B Compact for a 12 GB card' -ForegroundColor White
Write-Host '  -------------------------------------------------' -ForegroundColor DarkGray

$dataRoot = Get-StrataDataDir
$folder = Join-Path $dataRoot 'models\qwen4-35b-a3b'

Write-Head 'Where the files go'
Write-Info $folder
if ($Pack -eq 'v2') {
    Write-Info 'pack: v2, 11.5 GB - less to fetch and the faster of the two on a 12 GB card'
} else {
    Write-Info 'pack: v3 QAT, 15.3 GB - the build Strata itself pins as current'
}
if ($SkipDrafter) { Write-Info 'draft layer: skipped' }
if ($SkipVision) { Write-Info 'picture reader: skipped' }
if ($WithSteering) { Write-Info 'plus the qwen4-cyber steering vector (needs Set-Qwen4Steering.ps1 to take effect)' }

# How much still has to come down, and is there room for it?
$missing = [long]0
foreach ($item in $plan) {
    $target = Join-Path $folder $item.Local
    $complete = (Test-Path -LiteralPath $target) -and ((Get-Item -LiteralPath $target).Length -eq $item.Bytes)
    $have = [long]0
    $partial = $target + '.part'
    if (Test-Path -LiteralPath $partial) { $have = [long](Get-Item -LiteralPath $partial).Length }
    if (-not $complete) {
        # long arithmetic everywhere: these files are far past Int32
        $need = [long]$item.Bytes - $have
        if ($need -lt [long]0) { $need = [long]0 }
        $missing = [long]($missing + $need)
    }
}

Write-Head 'Room on disk'
$driveLetter = (Split-Path -Qualifier $dataRoot).TrimEnd(':')
$free = [long]0
try { $free = (Get-PSDrive $driveLetter).Free } catch { }
Write-Info ('free: ' + (Format-Gb $free) + '   still to download: ' + (Format-Gb $missing))
if ($free -lt $missing) {
    Write-Bad 'not enough free space for this download. Free up space and run the script again.'
    Read-Host 'Press Enter to close' | Out-Null
    return
}
if (($free - $missing) -lt (6GB)) {
    Write-Note 'tight: Strata also needs a few GB beside the model the first time it prepares the pack.'
} else {
    Write-Ok 'plenty of room'
}

Write-Head 'Downloading'
Write-Info 'a progress bar, speed and ETA appear for each file'
Write-Info 'Ctrl+C stops it; run the script again and it resumes where it left off'
Write-Host ''

$n = 0
foreach ($item in $plan) {
    $n++
    Write-Host ('[' + $n + '/' + $plan.Count + '] ' + $item.Local + '  -  ' + $item.Role) -ForegroundColor White
    [void](Get-OneFile $item $folder $bases)
    Write-Host ''
}

# ---------------------------------------------------------------- summary
Write-Head 'Result'
$missingNow = @()
foreach ($item in $plan) {
    $target = Join-Path $folder $item.Local
    if ((Test-Path -LiteralPath $target) -and ((Get-Item -LiteralPath $target).Length -eq $item.Bytes)) {
        Write-Ok ($item.Local + '  ' + (Format-Gb $item.Bytes))
    } else {
        Write-Bad ($item.Local + '  missing')
        $missingNow += $item.Local
    }
}

if ($missingNow.Count -gt 0) {
    Write-Host ''
    Write-Note ('not finished: ' + ($missingNow -join ', '))
    Write-Info 'run the same script again - finished files are skipped and half files resume'
} else {
    Write-Host ''
    Write-Ok 'all files are in place and verified'
    Write-Host ''
    Write-Host '  Next, in Strata:' -ForegroundColor White
    Write-Info '1. Open the app and go to Models.'
    Write-Info '2. Qwen4-35B-A3B should show as installed (Compact). If not, choose'
    Write-Info '   "Use model files I already have" and pick the folder above.'
    Write-Info '3. The first start downloads the Qwen4 engine (756 MB) and prepares the pack;'
    Write-Info '   close other heavy apps, it needs several GB of free disk and system RAM.'
    if ($WithSteering -or (Test-Path -LiteralPath (Join-Path $folder 'qwen4-perlayer-glp.gguf'))) {
        Write-Info '4. Run Set-Qwen4Steering.ps1 to switch the cyber/uncensored vector on for this model.'
    }
}

# the header file holds the token: remove it before finishing
if ($authHeaderFile -and (Test-Path -LiteralPath $authHeaderFile)) {
    Remove-Item -LiteralPath $authHeaderFile -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Read-Host 'Press Enter to close this window' | Out-Null
