<#
  criteria.ps1 — research the colour criteria (weak / normal / strong cut-offs) of one or more sectors
  from trustworthy published data (Damodaran NYU Stern industry datasets first), with the sources cited.

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\criteria.ps1 -Sector semi
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\criteria.ps1 -All
  Writes data\criteria\<sector>.json and rebuilds criteria.js (window.CRITERIA). Uses the AI chosen for "analysis".
  Normally run through tools\update.ps1 -Parts criteria, or the "Update criteria" button under the peer table.
#>
param([string[]]$Sector, [switch]$All, [string]$Account, [string]$Model)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$html = [IO.File]::ReadAllText($AiHtml, $Utf8)
$names = [ordered]@{}; foreach ($m in [regex]::Matches($html, "(?m)^  (\w+):\{s:'([^']+)', s_th:")) { $names[$m.Groups[1].Value] = $m.Groups[2].Value }
$Sector = @($Sector | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ })
if ($All) { $Sector = @($names.Keys) }
if (-not $Sector.Count) { throw "Give -Sector $(@($names.Keys) -join '|') (or several, comma separated) or -All." }
$prompt = [IO.File]::ReadAllText((Join-Path $AiRoot 'ai\criteria-prompt.md'), $Utf8)
$schemaPath = Join-Path $AiRoot 'ai\criteria-schema.json'
$dir = Join-Path $DataDir 'criteria'; if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
$lens = Get-LensMap
$keys = 'g_rev', 'g_gp', 'q_gpa', 'q_om', 'q_fcfm', 'q_roa', 'q_de'

$failed = @()
foreach ($s in $Sector) {
  $key = "C-$s"
  try {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if (-not $names.Contains($s)) { throw "No sector '$s' on the page." }
    # GetEnumerator, not .Keys: a ticker named KEYS would shadow the property.
    $tick = @($lens.GetEnumerator() | Where-Object { $_.Value -eq $s } | ForEach-Object { $_.Key } | Sort-Object)
    $who = Resolve-AiChoice 'analysis' $Account $Model
    Write-JobStatus $key 'running' "$($who.profile.label) $($who.model) is researching the $($names[$s]) criteria"
    $stocks = ($tick | ForEach-Object { $c = Get-Company $_; if ($c) { "- $($c.ticker): $($c.name). $($c.does)" } }) -join "`n"
    $text = "$prompt`n`nSECTOR: $($names[$s]) ($s)`nTODAY: $((Get-Date).ToString('yyyy-MM-dd'))`n`nSTOCKS IN THIS SECTOR ON THE PAGE (to judge which industry groups fit)`n$stocks"
    $switch = { param($c, $why) Write-JobStatus $key 'running' "$why. $($c.profile.label) $($c.model) is researching instead" }
    $res = Invoke-AIFallback -Task analysis -Prompt $text -SchemaPath $schemaPath -Account $Account -Model $Model -OnSwitch $switch
    $body = $res.structured
    if (-not $body -or -not $body.metrics) { throw 'The AI answered, but not in the expected criteria format.' }

    # Keep only well-formed cut-offs; sources must be web links.
    $metrics = [ordered]@{}
    foreach ($m in @($body.metrics)) {
      $k = [string]$m.key; if ($keys -notcontains $k -or $metrics.Contains($k)) { continue }
      $lo = [double]$m.lo; $hi = [double]$m.hi
      if ([double]::IsNaN($lo) -or [double]::IsNaN($hi) -or $hi -le $lo) { continue }
      if ($k -ne 'q_de' -and ([math]::Abs($lo) -gt 5 -or [math]::Abs($hi) -gt 5)) { continue }   # percent given as 15 instead of 0.15
      $src = @($m.sources | Where-Object { ([string]$_.url) -match '^https?://' } | ForEach-Object { [ordered]@{ title = [string]$_.title; publisher = [string]$_.publisher; url = [string]$_.url; date = [string]$_.date } })
      $metrics[$k] = [ordered]@{ lo = $lo; hi = $hi; anchor = [string]$m.anchor; method = $(if ($src.Count) { [string]$m.method } else { 'none' }); why_en = [string]$m.why_en; why_th = [string]$m.why_th; sources = @($src) }
    }
    if (-not $metrics.Count) { throw 'No usable cut-offs in the answer.' }
    $out = [ordered]@{ sector = $s; name = $names[$s]; industries = [string]$body.industries
      provider = $res.provider; model = $(if ($res.model) { $res.model } else { $res.provider }); account = $res.account
      generatedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); durationSec = [int]$sw.Elapsed.TotalSeconds; costUsd = $res.costUsd
      metrics = $metrics }
    [IO.File]::WriteAllText((Join-Path $dir "$s.json"), ($out | ConvertTo-Json -Depth 8), $Utf8)
    & (Join-Path $PSScriptRoot 'build-analysis.ps1')
    $sourced = @($metrics.Values | Where-Object { $_.sources.Count }).Count
    $miss = @($keys | Where-Object { -not $metrics.Contains($_) })
    Write-JobStatus $key 'done' "$($metrics.Count) criteria, $sourced with sources$(if ($miss.Count) { "; missing: $($miss -join ', ')" })"
    Write-Host "[$key] $($metrics.Count) criteria ($sourced sourced) · $($body.industries)"
  } catch {
    $failed += $key
    Write-JobStatus $key 'error' $_.Exception.Message
    Write-Warning "[$key] $($_.Exception.Message)"
  }
}
if ($failed) { exit 1 }
