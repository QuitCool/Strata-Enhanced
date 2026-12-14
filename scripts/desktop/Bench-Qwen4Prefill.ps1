# Measure prefill speed at ~26k tokens under different engine settings.
$strata = "$env:LOCALAPPDATA\Programs\Strata\control\bin\strata.cmd"
$body = (1..1250 | ForEach-Object { "Item $_ : the quick brown fox jumps over the lazy dog near the river bank at dawn while the heron waits." }) -join "`n"

function Wait-Up {
    $deadline = (Get-Date).AddMinutes(6)
    while ((Get-Date) -lt $deadline) {
        try { $null = Invoke-RestMethod -Uri 'http://127.0.0.1:8080/v1/models' -TimeoutSec 5; return $true } catch { }
        Start-Sleep -Seconds 4
    }
    return $false
}
function Read-Prompt {
    $b = @{ model = 'qwen4-35b-a3b-compact'; messages = @(@{ role = 'user'; content = $body + "`n`nOne word: ok?" }); temperature = 0; max_tokens = 1; reasoning_effort = 'none' } | ConvertTo-Json -Depth 6
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $null = Invoke-RestMethod -Method Post -Uri 'http://127.0.0.1:8080/v1/chat/completions' -ContentType 'application/json' -Body $b -TimeoutSec 900
    $sw.Stop()
    return [math]::Round($sw.Elapsed.TotalSeconds, 1)
}

$variant = $args[0]
& $strata launch --stop --port 8080 2>&1 | Out-Null
Start-Sleep -Seconds 3

$launchArgs = @('launch', '--family', 'qwen4-35b-a3b', '--model', 'Compact', '--context', '131072', '--access', 'local', '--port', '8080', '--no-tui', '--yes')
foreach ($s in ($args | Select-Object -Skip 1)) { $launchArgs += "--set=$s" }
"== variant: $variant   sets: " + (($args | Select-Object -Skip 1) -join ' ')
& $strata @launchArgs 2>&1 | Select-Object -Last 3 | ForEach-Object { "   $_" }

if (-not (Wait-Up)) { "   server did not come up"; exit 1 }
$t = Read-Prompt
"   RESULT $variant : $t s for ~26k tokens  ($([math]::Round(26000 / $t)) tok/s)"
$log = Get-ChildItem "$env:LOCALAPPDATA\Strata\launch" -Filter '*.engine.log' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
Select-String -Path $log.FullName -Pattern 'tier:|prefill|chunk' | Select-Object -Last 3 | ForEach-Object { "   " + $_.Line.Trim() }
