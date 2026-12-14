#Requires -Version 5.1
# Live view of the running Qwen4 server: API request lines and engine lines, plus a health/status line.
# Read only. Closing this window does not stop the model.
param([int]$Port = 8080)

try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { $Host.UI.RawUI.WindowTitle = 'Qwen4 - live log' } catch { }

$base = 'http://127.0.0.1:' + $Port
$enc = New-Object System.Text.UTF8Encoding($false)
$dirs = @(
    @{ d = (Join-Path $env:LOCALAPPDATA 'Strata\runtime'); f = 'launch-*.server.log'; tag = 'api   '; c = 'Gray' }
    @{ d = (Join-Path $env:LOCALAPPDATA 'Strata\launch');  f = '*.engine.log';       tag = 'engine'; c = 'DarkGray' }
)

function Newest($d, $f) {
    if (-not (Test-Path -LiteralPath $d)) { return $null }
    $x = Get-ChildItem -LiteralPath $d -Filter $f -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($x) { return $x.FullName }
}

Clear-Host
Write-Host ''
Write-Host '  Qwen4 - live API and engine log' -ForegroundColor White
Write-Host ('  server: ' + $base + '/v1        Ctrl+C stops watching, the model keeps running') -ForegroundColor DarkGray
Write-Host ''

$tails = @()
foreach ($s in $dirs) {
    $p = Newest $s.d $s.f
    if (-not $p) { continue }
    Write-Host ('   watching ' + $p) -ForegroundColor DarkGray
    Get-Content -LiteralPath $p -Tail 8 -ErrorAction SilentlyContinue | ForEach-Object { if ($_) { Write-Host ('   ' + $s.tag + ' | ' + $_) -ForegroundColor $s.c } }
    $fs = [System.IO.File]::Open($p, 'Open', 'Read', 'ReadWrite')
    [void]$fs.Seek(0, 'End')
    $tails += [pscustomobject]@{ fs = $fs; pending = ''; tag = $s.tag; c = $s.c }
}
Write-Host ''

$last = Get-Date
try {
    while ($true) {
        foreach ($t in $tails) {
            try {
                if ($t.fs.Length -gt $t.fs.Position) {
                    $n = [int]($t.fs.Length - $t.fs.Position)
                    $buf = New-Object byte[] $n
                    $read = $t.fs.Read($buf, 0, $n)
                    if ($read -gt 0) {
                        $text = $t.pending + $enc.GetString($buf, 0, $read)
                        $parts = $text -split "`r?`n"
                        $t.pending = $parts[-1]
                        for ($i = 0; $i -lt ($parts.Count - 1); $i++) {
                            $line = $parts[$i].TrimEnd()
                            if ($line) { Write-Host ('   ' + $t.tag + ' | ' + $line) -ForegroundColor $t.c }
                        }
                    }
                }
            } catch { }
        }
        if (((Get-Date) - $last).TotalSeconds -ge 20) {
            $last = Get-Date
            try {
                $s = Invoke-RestMethod -Uri ($base + '/status') -TimeoutSec 4
                $state = if ($s.busy) { 'working (' + $s.generated + ' tokens)' } else { 'idle' }
                $line = '   -- ' + (Get-Date -Format 'HH:mm:ss') + '  ' + $state + ', free RAM ' + [math]::Round(((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB), 1) + ' GB'
                Write-Host $line -ForegroundColor Cyan
            } catch {
                Write-Host ('   -- ' + (Get-Date -Format 'HH:mm:ss') + '  server not answering') -ForegroundColor Yellow
            }
        }
        Start-Sleep -Milliseconds 400
    }
} finally {
    foreach ($t in $tails) { try { $t.fs.Dispose() } catch { } }
}
