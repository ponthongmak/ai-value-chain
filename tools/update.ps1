<#
  update.ps1 — manual update with any AI account. One entry point for every update.

  QUICK (fast, cheap; run it daily):
    -Scope quick                    financial figures (Yahoo, no AI) + news for layers 1-7 (light AI); fresh ones are skipped
  COSTLY (long, many tokens; update single stocks / one sector first):
    -Scope stock  -Target NVDA,ANT  analysis (and judging) for those stocks only    <- recommended
    -Scope sector -Target semi -Parts judge                                          one sector's judging
    -Scope sector -Target semi -Parts profile                                        one sector's company profiles (3 models)
    -Scope all -Parts analysis -Oldest 30                                            the 30 oldest analyses (~1.5 h)
    -Scope all -Parts analysis | judge | profile                                     everything: needs -Yes
    -Scope all -Parts criteria   (or -Scope sector -Target semi -Parts criteria)    peer-table colour cut-offs from cited sources
  OTHER:
    -Scope all | layer -Target 2 | sector -Target semi | figures [-Target NVDA]
    -Parts figures,news,analysis,judge,profile   limit what runs (judge = AI panel scores moat/opportunity;
                                    profile = plain-language company descriptions: GPT drafts, Claude revises, Gemini checks)
    -Account codex -Model gpt-...   which AI account/model (default: the task choices in ai-accounts.json)
    -DryRun                         show the jobs, what is skipped and the time estimate only
    -Force                          rerun results that are still fresh
    -Yes                            start a costly run (more than 30 analyses, or more than one sector of judging or profiles)

  Results newer than $FreshDays (common.ps1: figures 7, news 1, analysis 1, judge 30, profile 90 days) are skipped
  for all / layer / sector / quick. A stock scope always reruns its stocks.
  Runs 3 AI jobs at a time. When an account runs out of usage, the work carries on with the other signed-in
  accounts (no paid extra usage): analyses and news switch account, the judging panel and the profile steps leave
  that model out. The run stops only when every account is out.
  Log: logs\update-<yyyy-MM-dd-HHmm>.log
#>
param([ValidateSet('all', 'layer', 'sector', 'stock', 'figures', 'quick')][string]$Scope = 'all', [string[]]$Target,
  [string[]]$Parts, [string]$Account, [string]$Model, [int]$Parallel = 3, [int]$Oldest = 0, [switch]$DryRun, [switch]$Force, [switch]$Yes)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

# ---- expand the scope into jobs (shared with the page's Update panel: Get-UpdatePlan in common.ps1)
$partList = @($Parts | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$needJudges = $Scope -notin 'figures', 'quick' -and (-not $partList.Count -or $partList -contains 'judge')
$judges = if ($needJudges) { @(Get-ActiveJudges) } else { @() }   # signed-in panel members only (checking runs each CLI)
if ($needJudges) {
  foreach ($j in @(Get-Judges)) { if (@($judges | Where-Object { $_.profile -eq $j.profile }).Count) { continue }
    $why = if (-not (Test-PanelOn $j)) { "switched off" } elseif ($n = Get-LimitNote $j.profile) { $n } else { "not signed in" }
    Write-Host "  judge left out: $($j.model) ($why)" -ForegroundColor Yellow }
}
$plan = Get-UpdatePlan -Scope $Scope -Target $Target -Parts $partList -Force:$Force -Judges $judges -Oldest $Oldest
$aiArgs = @(); if ($Account) { $aiArgs += @('-Account', $Account) }; if ($Model) { $aiArgs += @('-Model', $Model) }
$newsJobs = @($plan.news | ForEach-Object { @{ key = $_; script = 'news.ps1'; args = @('-Layer', $_.Substring(1)) + $aiArgs } })
$anaJobs = @($plan.analysis | ForEach-Object { @{ key = $_; script = 'analyze.ps1'; args = @('-Ticker', $_) + $aiArgs } })
$judgeJobs = @($plan.judge | ForEach-Object { @{ key = $_.key; script = 'judge.ps1'; args = $_.args } })
$profJobs = @($plan.profile | ForEach-Object { @{ key = $_.key; script = 'profile.ps1'; args = $_.args } })
# Colour criteria (sourced cut-offs for the peer table): only when asked for with -Parts criteria. all = every sector.
$critSectors = @(if ($partList -contains 'criteria') { $lm = Get-LensMap; $ls = @($lm.GetEnumerator() | ForEach-Object { $_.Value } | Select-Object -Unique | Sort-Object)
  if ($Scope -eq 'sector') { $ls | Where-Object { $Target -contains $_ -or (($Target -join ',') -split ',') -contains $_ } } else { $ls } })
$critJobs = @($critSectors | ForEach-Object { @{ key = "C-$_"; script = 'criteria.ps1'; args = @('-Sector', $_) + $aiArgs } })
if ($critJobs.Count) { Write-Host "  criteria  $($critSectors -join ', ') (one light AI research job per sector)" }

$est = $plan.estimate
Write-Host "Update: scope=$Scope target=$($Target -join ',') account=$(if ($Account) { $Account } else { '(task default)' }) model=$(if ($Model) { $Model } else { '(default)' })"
$what = @{
  figures = "$($plan.figures.Count) stocks (Yahoo)"; news = ($plan.news -join ', ')
  analysis = "$($plan.analysis.Count) stocks$(if ($plan.analysisTotal -gt $plan.analysis.Count) { " (oldest of $($plan.analysisTotal))" })"
  judge = "$($plan.judge.Count) runs, $($plan.judgeSectors) sector(s)"
  profile = "$($plan.profile.Count) sector(s), $(if ($est.Contains('profile')) { $est.profile.stocks }) stocks" }
$weightText = @{ none = 'no AI'; light = 'light AI'; heavy = 'HEAVY AI' }
foreach ($part in 'figures', 'news', 'analysis', 'judge', 'profile') {
  if (-not $est.Contains($part)) { continue }
  $e = $est[$part]; $tk = if ($e.tokensPerJob) { ', ~{0:N0} tokens/job' -f $e.tokensPerJob } else { '' }
  Write-Host ("  {0,-9} {1,-34} {2,-9} {3}{4}" -f $part, $what[$part], (Format-Minutes $e.minutes), $weightText[$e.weight], $tk)
}
if (-not $est.Count) { if (-not $critJobs.Count) { Write-Host '  nothing to run' } } else { Write-Host "  total $(Format-Minutes $plan.totalMinutes)" }
if ($plan.skipped.Count) { Write-Host "  skipped, still fresh (-Force to rerun): $($plan.skipped.Count) ($(($plan.skipped | Select-Object -First 12) -join ', ')$(if ($plan.skipped.Count -gt 12) { ', ...' }))" }
if ($plan.costly -and -not $Yes) {
  Write-Host "`nCOSTLY: $(Format-Minutes $plan.totalMinutes) and many tokens." -ForegroundColor Yellow
  Write-Host "  Cheaper first: update single stocks (-Scope stock -Target NVDA,AMD), one sector's judging or profiles (-Scope sector -Target semi -Parts judge)," -ForegroundColor Yellow
  Write-Host "  or the oldest analyses only (-Scope all -Parts analysis -Oldest 30). To run this anyway, add -Yes." -ForegroundColor Yellow
  return
}
if ($DryRun) { return }

$logDir = Join-Path $AiRoot 'logs'; if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Force $logDir | Out-Null }
Start-Transcript -Path (Join-Path $logDir ("update-{0}.log" -f (Get-Date -Format 'yyyy-MM-dd-HHmm'))) | Out-Null
$done = @(); $failed = @(); $stopped = ''; $outSkipped = @()
function Get-Status([string]$key) { $f = Join-Path $AiJobs "$key.json"; if (Test-Path $f) { try { return [IO.File]::ReadAllText($f, $Utf8) | ConvertFrom-Json } catch {} }; return $null }
function Start-Tool([string]$script, [string[]]$a) { Start-Process powershell -PassThru -WindowStyle Hidden -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $PSScriptRoot $script)`"") + $a) }
# Run jobs (key, script, args) $Parallel at a time. A usage limit stops the run only when every account is out:
# analysis / news / profile jobs already switch to the remaining accounts, so their limit error means none is left;
# a judge's limit only leaves that judge's other sectors out.
$authDead = @{}   # provider -> sign-in error; that provider's remaining jobs are skipped
function Invoke-Jobs($jobs) {
  $q = [System.Collections.Generic.Queue[object]]::new(); $jobs | ForEach-Object { $q.Enqueue($_) }
  while ($q.Count -and -not $script:stopped) {
    $batch = @()
    while ($q.Count -and $batch.Count -lt $Parallel) {
      $j = $q.Dequeue(); $prov = Get-JobProvider $j.key $Account $Model
      if ($j.key -match '^J-[a-z]+-(.+)$' -and ($note = Get-LimitNote $Matches[1])) {
        Write-JobStatus $j.key 'skipped' "$note; the other judges carry on. Score this sector again after that."; $script:outSkipped += $j.key; continue
      }
      if ($j.key -match '^J-' -and $prov -and $authDead.ContainsKey($prov)) {   # analyses / news switch account by themselves
        $m = "$($SignInHint[$prov]) sign-in expired: open AI accounts, $($SignInHint[$prov]), Sign in. Then update again."
        Write-JobStatus $j.key 'error' $m; $script:failed += $j.key; continue
      }
      $j.prov = $prov; $batch += $j
    }
    if (-not $batch.Count) { break }
    Write-Host "$(Get-Date -Format HH:mm) running: $($batch.key -join ', ')  ($($q.Count) waiting)"
    $procs = @($batch | ForEach-Object { Write-JobStatus $_.key 'queued' 'Starting'; Start-Tool $_.script $_.args })
    $procs | ForEach-Object { $_.WaitForExit() }
    foreach ($j in $batch) {
      $s = Get-Status $j.key
      if ($s -and $s.state -eq 'done') { $script:done += $j.key }
      elseif ($s -and $s.state -eq 'skipped') { $script:outSkipped += $j.key; Write-Warning "$($j.key): $($s.message)" }   # a judge out of usage; the others carry on
      else { $msg = if ($s) { [string]$s.message } else { 'no status' }; $script:failed += $j.key; Write-Warning "$($j.key): $msg"
        if (Test-LimitError $msg) {
          if ($j.key -match '^J-') { Write-Warning "$($j.key): that judge is out of usage; the others carry on." }
          else { $script:stopped = "every account is out of usage ($($j.key)): $msg" } }
        elseif ($j.prov -and (Test-AuthError $msg) -and -not $authDead.ContainsKey($j.prov)) {
          $authDead[$j.prov] = $msg; Write-Warning "$($SignInHint[$j.prov]) sign-in failed; skipping its other jobs. Sign in again under AI accounts." } }
    }
  }
  return @($q.ToArray() | ForEach-Object { $_.key })
}
$left = @()
if ($plan.figures.Count) {
  Write-Host "`n--- figures (Yahoo) ---"
  $p = Start-Tool 'fundamentals.ps1' ($(if ($plan.figuresAll) { @('-All') } else { @('-Ticker', ($plan.figures -join ',')) }) + '-Quiet'); $p.WaitForExit()
  $fs = Get-Status 'FUND'; if ($fs.state -eq 'done') { $done += 'figures' } else { $failed += 'figures' }; if ($fs) { Write-Host "  $($fs.message)" }
}
if ($newsJobs.Count -and -not $stopped) { Write-Host "`n--- news ---"; $left += Invoke-Jobs $newsJobs }
elseif ($newsJobs.Count) { $left += $newsJobs.key }
if ($anaJobs.Count -and -not $stopped) { Write-Host "`n--- analyses ---"; $left += Invoke-Jobs $anaJobs }
elseif ($anaJobs.Count) { $left += $anaJobs.key }
if ($judgeJobs.Count -and -not $stopped) { Write-Host "`n--- judging panel ---"; $left += Invoke-Jobs $judgeJobs }
elseif ($judgeJobs.Count) { $left += $judgeJobs.key }
if ($profJobs.Count -and -not $stopped) { Write-Host "`n--- company profiles (draft > revise > check) ---"; $left += Invoke-Jobs $profJobs }
elseif ($profJobs.Count) { $left += $profJobs.key }
if ($critJobs.Count -and -not $stopped) { Write-Host "`n--- colour criteria (sourced) ---"; $left += Invoke-Jobs $critJobs }
elseif ($critJobs.Count) { $left += $critJobs.key }

Write-Host "`n=== done: $($done.Count) | failed: $($failed.Count) | skipped (fresh): $($plan.skipped.Count) ==="
if ($done) { Write-Host "Updated: $($done -join ', ')" }
if ($failed) { Write-Host "Failed: $($failed -join ', ')" -ForegroundColor Yellow }
if ($outSkipped) { Write-Host "Left out (that account is out of usage; run them again later): $($outSkipped -join ', ')" -ForegroundColor Yellow }
$lim = Get-AccountLimits; foreach ($id in @($lim.get_Keys())) { Write-Host "OUT OF USAGE: $(Get-LimitNote $id). Its work went to the other accounts." -ForegroundColor Yellow }
if ($stopped) { Write-Host "STOPPED ($stopped). Not reached: $($left -join ', ')" -ForegroundColor Yellow }
foreach ($p in $authDead.Keys) { Write-Host "SIGN IN AGAIN: $($SignInHint[$p]) (AI accounts, $($SignInHint[$p]), Sign in). Its jobs were skipped." -ForegroundColor Yellow }
Stop-Transcript | Out-Null
