# Install the locally built strata-q4-lite (with control-vector support, PR #9134)
# into the q4_lite engine component, keeping the stock binary as a backup.
$ErrorActionPreference = 'Stop'
$eng = Join-Path $env:LOCALAPPDATA 'Strata\components\shapes\q4_lite\engine\0.1.79-windows-x86_64-cuda-cuda13'
$new = 'D:\strata-build\q4cvec\strata-q4-lite.exe'
$dll = 'C:\cuda\v13.0\bin\x64\cudart64_13.dll'

if (-not (Test-Path $new)) { throw "no built engine at $new" }
if (-not (Test-Path $eng)) { throw "no engine component at $eng" }

# 1. stop the model so the exe is not locked
$strata = Join-Path $env:LOCALAPPDATA 'Programs\Strata\control\bin\strata.cmd'
& $strata launch --stop --port 8080 2>&1 | ForEach-Object { "   $_" }
Start-Sleep -Seconds 3

# 2. back up the stock binary once
$stockBak = Join-Path $eng 'strata-q4-lite.exe.0.1.79-stock'
$target = Join-Path $eng 'strata-q4-lite.exe'
if (-not (Test-Path $stockBak)) {
    Copy-Item $target $stockBak -Force
    "   backed up stock engine -> $stockBak"
} else { "   stock backup already present" }

# 3. swap in the new engine (+ the cudart it links against)
Copy-Item $new $target -Force
"   installed $([math]::Round((Get-Item $target).Length/1MB,1)) MB -> $target"
if ((Test-Path $dll) -and -not (Test-Path (Join-Path $eng 'cudart64_13.dll'))) {
    Copy-Item $dll $eng -Force
    "   added cudart64_13.dll"
}

# 4. confirm the feature line
$feat = (& $target --features 2>&1) -join ' '
"   --features: $feat"
if ($feat -match 'cvec=1') { "   OK: control vector supported" } else { "   WARNING: cvec=1 is not reported" }

# 5. stock engine still there for rollback
"   rollback: copy '$stockBak' over '$target'"
