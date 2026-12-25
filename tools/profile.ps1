<#
  profile.ps1 — plain-language company profiles ("What the company does" on the Overview tab) for one sector.
  Three models in turn, a few stocks per round (settings: DefaultProfileSteps in common.ps1, or "profileSteps"
  in ai-accounts.json):
    1. draft   Codex gpt-6.2-astra         writes every field in English and Thai
    2. revise  Claude claude-opus-5-5      makes it simpler and clearer, fixes errors
    3. check   Antigravity gemini-4-neon   checks the facts, changes only what is wrong, lists each change
  Each step can be switched off and its model changed on the page (Update panel or AI accounts).
  A step whose account is not signed in, or that hits a usage limit during the job, is skipped and the remaining
  models carry on: the next model drafts if the drafter is out; without the checker the profiles are marked
  "not checked". A failed revise or check keeps the previous step's text. The job fails only when all three are out.

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\profile.ps1 -Sector semi
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\profile.ps1 -Sector semi -Ticker NVDA,AVGO   (only these; merged)
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\profile.ps1 -Sector semi -Missing            (finish a stopped run)
  Writes data\profiles\<sector>.json and rebuilds profiles.js. Normally run through tools\update.ps1 (part "profile").
#>
param([Parameter(Mandatory = $true)][string]$Sector, [string[]]$Ticker, [int]$Chunk = 5, [switch]$Missing)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$key = "P-$Sector"
$Levels = 'core', 'large', 'part', 'small'
try {
  $sw = [Diagnostics.Stopwatch]::StartNew()   # saved as durationSec: the Update panel's time estimates use it
  $lens = Get-LensMap
  # GetEnumerator, not .Keys: a ticker named KEYS would shadow the .Keys property of the table.
  $tick = @($lens.GetEnumerator() | Where-Object { $_.Value -eq $Sector } | ForEach-Object { $_.Key } | Sort-Object)
  $only = @($Ticker | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ } | ForEach-Object { $_.ToUpper() })
  if ($only.Count) { $tick = @($tick | Where-Object { $only -contains $_ }) }
  if (-not $tick.Count) { throw "No stocks in sector '$Sector'$(if ($only.Count) { " among $($only -join ', ')" })." }
  # -Missing: finish a stopped run, writing only the stocks the sector file does not have yet.
  if ($Missing) {
    $pf = Get-ResultFile $key; $have = @()
    if (Test-Path $pf) { try { $have = @(([IO.File]::ReadAllText($pf, $Utf8) | ConvertFrom-Json).stocks.PSObject.Properties.Name) } catch {} }
    $tick = @($tick | Where-Object { $have -notcontains $_ })
    if (-not $tick.Count) { Write-JobStatus $key 'done' 'All stocks already have a profile'; Write-Host "[$key] nothing missing"; exit 0 }
  }

  # ---- which steps can run (signed-in accounts only)
  Write-JobStatus $key 'running' 'Checking which AI accounts are signed in'
  $acc = Get-Accounts; $avail = @{}
  foreach ($s in @(Get-ProfileSteps | Where-Object { Test-PanelOn $_ })) {   # steps switched off on the page are left out
    $prof = @($acc.profiles | Where-Object { $_.id -eq $s.profile })[0]
    if ($prof -and (Get-ProfileStatus $prof).signedIn) { $avail[[string]$s.role] = $s }
  }
  $draft = $avail['draft']; $revise = $avail['revise']; $check = $avail['check']
  if (-not ($draft -or $revise -or $check)) { throw 'None of the chosen profile models is signed in. Sign in under AI accounts, or switch another model on.' }
  # Accounts that hit a usage limit or lost their sign-in during this job: the remaining models carry on without them.
  # Accounts other jobs found out of usage (until they reset) count as stopped from the start.
  $dead = @{}
  foreach ($e in (Get-AccountLimits).GetEnumerator()) { $dead[[string]$e.Key] = Get-LimitNote $e.Key }
  $alive = { param($s) $s -and -not $dead.ContainsKey([string]$s.profile) }
  if (-not @(@($draft, $revise, $check) | Where-Object { & $alive $_ }).Count) { throw "Every profile model hit a usage limit or sign-in problem: $(@($dead.Values) -join ' | ')" }
  foreach ($s in @($draft, $revise, $check)) { if ($s -and -not (& $alive $s)) { Write-Warning "[$key] $($dead[[string]$s.profile]); $($s.role) step left out." } }

  # ---- facts per stock: name, layers (with sub-sectors), current one-liner, revenue mix
  $layers = Get-Layers
  $info = @{}
  foreach ($t in $tick) {
    $c = Get-Company $t
    $ls = @($layers | Where-Object { $_.tickers -contains $t })
    $lText = ($ls | ForEach-Object { $L = $_; $subs = @($L.subs | Where-Object { $_.tickers -contains $t } | ForEach-Object { $_.name }); "L$($L.n) $($L.name) ($($subs -join '; '))" }) -join ' | '
    $info[$t] = [pscustomobject]@{ layers = @($ls | ForEach-Object { $_.n })
      facts = "- $t | $($c.name) ($($c.tv))`n  layers: $lText$(if ($ls.Count -gt 1) { '  <- more than one layer: fill layers[]' })`n  current one-line description: $($c.does)$(if ($c.mix) { "`n  revenue mix (estimate): $($c.mix)" })" }
  }
  $base = [IO.File]::ReadAllText((Join-Path $AiRoot 'ai\profile-prompt.md'), $Utf8) + "`n`nTODAY: $((Get-Date).ToString('yyyy-MM-dd'))"
  $schema = Join-Path $AiRoot 'ai\profile-schema.json'

  # Keep only well-formed rows for the asked tickers; layers only for multi-layer stocks and their own layers.
  function Get-Rows($res, [string[]]$want) {
    $out = [ordered]@{}
    foreach ($r in @($res.structured.stocks)) {
      $t = ([string]$r.ticker).ToUpper(); if ($want -notcontains $t -or $out.Contains($t)) { continue }
      if (-not $r.en -or -not $r.th -or -not $r.en.oneLine -or -not $r.th.oneLine) { continue }
      $ln = $info[$t].layers
      $clean = { param($x) [ordered]@{ oneLine = [string]$x.oneLine; sells = [string]$x.sells; buyers = [string]$x.buyers; money = [string]$x.money; ai = [string]$x.ai
        layers = @(if ($ln.Count -gt 1) { @($x.layers) | Where-Object { $_ -and $ln -contains [int]$_.n -and $_.text } | ForEach-Object { [ordered]@{ n = [int]$_.n; text = [string]$_.text } } }) } }
      $out[$t] = [ordered]@{ aiLevel = $(if ($Levels -contains [string]$r.aiLevel) { [string]$r.aiLevel } else { 'part' }); en = (& $clean $r.en); th = (& $clean $r.th)
        issues = @(@($r.issues) | Where-Object { $_ } | ForEach-Object { [string]$_ }) }
    }
    return $out
  }
  $stat = [ordered]@{}   # role + account -> { role, account, model, sec, tokens, calls, errors }
  function Add-Stat([string]$role, $step, $res, [double]$sec, [string]$err) {
    $k = "$role-$($step.profile)"
    if (-not $stat.Contains($k)) { $stat[$k] = [ordered]@{ role = $role; account = $step.profile; model = $step.model; sec = 0; tokens = $null; calls = 0; errors = @() } }
    $s = $stat[$k]; $s.sec += [int]$sec; $s.calls++
    if ($res -and $res.tokens) { $s.tokens = [int64]$s.tokens + $res.tokens }
    if ($err) { $s.errors += $err }
  }
  # One model call for some stocks; the text of the previous step goes in as JSON.
  function Invoke-Step([string]$role, $step, [string[]]$ts, $prev, [string]$task) {
    $prompt = $base + "`n`n$task`n`nCOMPANIES`n" + (($ts | ForEach-Object { $info[$_].facts }) -join "`n")
    if ($prev) { $prompt += "`n`nPROFILES TO WORK ON (JSON)`n" + ((@($ts | Where-Object { $prev.Contains($_) } | ForEach-Object { $p = $prev[$_]; [ordered]@{ ticker = $_; aiLevel = $p.aiLevel; en = $p.en; th = $p.th; issues = @() } }) | ConvertTo-Json -Depth 8 -Compress)) }
    $t0 = $sw.Elapsed.TotalSeconds; $res = $null
    try {
      $res = Invoke-AI -Task 'profile' -Prompt $prompt -SchemaPath $schema -Account $step.profile -Model $step.model -Effort $step.effort
      $rows = Get-Rows $res $ts
      Add-Stat $role $step $res ($sw.Elapsed.TotalSeconds - $t0) $(if ($rows.Count) { '' } else { 'answer not in the expected format' })
      return $rows
    } catch {
      $m = $_.Exception.Message; Add-Stat $role $step $res ($sw.Elapsed.TotalSeconds - $t0) $m
      if ((Test-LimitError $m) -or (Test-AuthError $m)) { $dead[[string]$step.profile] = $m; Write-Warning "[$key] $($step.model) stopped ($m); the other models carry on." }
      return [ordered]@{}
    }
  }
  # Antigravity takes the prompt on the command line (about 32,000 characters at most): smaller groups for it.
  function Split-ForStep($step, [string[]]$ts) {
    if ((@($acc.profiles | Where-Object { $_.id -eq $step.profile })[0]).provider -ne 'antigravity' -or $ts.Count -le 2) { return ,@(,$ts) }
    $h = [int][math]::Ceiling($ts.Count / 2); return @(,$ts[0..($h - 1)]) + @(,$ts[$h..($ts.Count - 1)])
  }

  $TaskDraft = 'STEP: DRAFT. Write the profiles from scratch. Check current products, customers and business model with web search. Return every company; issues = [].'
  $TaskRevise = 'STEP: REVISE. Another model drafted the profiles below. Improve them for a non-expert reader: simpler words, shorter sentences, every FIELD and STYLE rule followed, natural Thai, and correct facts (check with web search where unsure). Keep what is already good. Return every company in the same format; issues = [].'
  $TaskCheck = 'STEP: FACT-CHECK. Two other models wrote and revised the profiles below. Check every fact (products, customers, how it makes money, AI role, aiLevel, layer roles) against current sources with web search, and check the Thai says the same as the English. Fix only what is wrong, out of date, misleading or unclear; keep everything else word for word. In issues list each change as one short English sentence (empty if none). Return every company in the same format.'

  # ---- existing file (a -Ticker run merges into it)
  $file = Get-ResultFile $key
  if (-not (Test-Path (Split-Path $file))) { New-Item -ItemType Directory -Force (Split-Path $file) | Out-Null }
  $old = $null; if (Test-Path $file) { try { $old = [IO.File]::ReadAllText($file, $Utf8) | ConvertFrom-Json } catch {} }
  $stocks = [ordered]@{}
  if ($old -and $old.stocks) { $old.stocks.PSObject.Properties | ForEach-Object { if ($lens[$_.Name] -eq $Sector) { $stocks[$_.Name] = $_.Value } } }
  $partial = $only.Count -and $old
  function Save-Profiles([switch]$Final) {
    $o = [ordered]@{ sector = $Sector
      # Only a finished whole-sector run sets generatedAt (it decides freshness); each stock also has its own "at".
      generatedAt = $(if ($Final -and -not $only.Count -and -not @($lens.GetEnumerator() | Where-Object { $_.Value -eq $Sector -and -not $stocks.Contains($_.Key) }).Count) { (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } elseif ($old) { $old.generatedAt } else { $null })
      durationSec = $(if ($partial -and $old.durationSec) { $old.durationSec } else { [int]$sw.Elapsed.TotalSeconds })
      secPerStock = $(if ($partial -and $old.secPerStock) { $old.secPerStock } elseif ($got) { [int]($sw.Elapsed.TotalSeconds / $got) } else { $null })
      tokens = $(if ($partial) { $old.tokens } else { $t = @($stat.Values | ForEach-Object { $_.tokens } | Where-Object { $_ }); if ($t.Count) { [int64]($t | Measure-Object -Sum).Sum } else { $null } })
      complete = [bool]$Final
      steps = @($stat.Values | ForEach-Object { [ordered]@{ role = $_.role; account = $_.account; model = $_.model; sec = $_.sec; tokens = $_.tokens; calls = $_.calls; errors = @($_.errors | Select-Object -First 3) } })
      stocks = $stocks }
    for ($try = 1; ; $try++) { try { [IO.File]::WriteAllText($file, ($o | ConvertTo-Json -Depth 8), $Utf8); break } catch { if ($try -ge 10) { throw }; Start-Sleep -Milliseconds (300 * $try) } }
  }

  # ---- rounds of $Chunk stocks: draft -> revise -> check
  $groups = @(for ($i = 0; $i -lt $tick.Count; $i += $Chunk) { ,@($tick[$i..([math]::Min($i + $Chunk, $tick.Count) - 1)]) })
  $got = 0; $unchecked = 0; $fixes = 0; $g = 0
  foreach ($ts in $groups) {
    $g++; $tag = "round $g/$($groups.Count) ($($ts -join ', '))"
    # Draft with the first model still working (drafter, then reviser, then checker); the drafter does not also revise or check.
    $rows = [ordered]@{}; $drafter = $null
    foreach ($s in @($draft, $revise, $check)) {
      if (-not (& $alive $s)) { continue }
      Write-JobStatus $key 'running' "Profiles $Sector $tag`: drafting with $($s.model)"
      $rows = Invoke-Step 'draft' $s $ts $null $TaskDraft
      if ($rows.Count) { $drafter = $s; break }   # otherwise (limit, error or a bad answer) the next model drafts
    }
    if (-not $rows.Count) {
      if (-not @(@($draft, $revise, $check) | Where-Object { & $alive $_ }).Count) { throw "Every profile model hit a usage limit or sign-in problem: $(($dead.GetEnumerator() | ForEach-Object { "$($_.Key): $($_.Value)" }) -join ' | ')" }
      Write-Warning "[$key] $tag`: no usable draft"; continue
    }
    $by = [ordered]@{ draft = $drafter.model; revise = $null; check = $null }
    if ((& $alive $revise) -and $revise -ne $drafter) {
      Write-JobStatus $key 'running' "Profiles $Sector $tag`: revising with $($revise.model)"
      $rv = Invoke-Step 'revise' $revise @($rows.get_Keys()) $rows $TaskRevise
      foreach ($t in @($rv.get_Keys())) { $rows[$t] = $rv[$t]; $rows[$t].issues = @() }
      if ($rv.Count) { $by.revise = $revise.model }
    }
    $checked = @{}
    if ((& $alive $check) -and $check -ne $drafter) {
      Write-JobStatus $key 'running' "Profiles $Sector $tag`: fact-checking with $($check.model)"
      foreach ($part in (Split-ForStep $check @($rows.get_Keys()))) {
        $ck = Invoke-Step 'check' $check $part $rows $TaskCheck
        foreach ($t in @($ck.get_Keys())) { $rows[$t] = $ck[$t]; $checked[$t] = $true }
      }
    }
    foreach ($t in @($rows.get_Keys())) {
      $r = $rows[$t]; $ok = $checked.ContainsKey($t)
      if (-not $ok) { $r.issues = @(); $unchecked++ } else { $fixes += @($r.issues).Count }
      $b = [ordered]@{ draft = $by.draft; revise = $by.revise; check = $(if ($ok) { $check.model } else { $null }) }
      $stocks[$t] = [ordered]@{ aiLevel = $r.aiLevel; en = $r.en; th = $r.th; issues = $r.issues; checked = $ok; by = $b; at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
      $got++
    }
    Save-Profiles
  }
  if (-not $got) { throw "No usable profiles. $((@($stat.Values | ForEach-Object { $_.errors }) | Select-Object -First 1))" }
  Save-Profiles -Final
  & (Join-Path $PSScriptRoot 'build-analysis.ps1')
  $miss = @($tick | Where-Object { -not $stocks.Contains($_) })
  $who = (@($stat.Values | Where-Object { -not $_.errors.Count -or $_.calls -gt $_.errors.Count } | ForEach-Object { $_.model }) | Select-Object -Unique) -join ' > '
  # Worded without "limit" so the update runner does not mistake a finished job for a stopped one.
  $off = if ($dead.Count) { "; stopped part-way: $(@($dead.get_Keys()) -join ', ')" } else { '' }
  $msg = "$got profiles ($who)$(if ($fixes) { "; $fixes fact fixes" })$(if ($unchecked) { "; $unchecked not fact-checked" })$off$(if ($miss.Count) { "; missing: $($miss -join ', ')" })"
  Write-JobStatus $key 'done' $msg
  Write-Host "[$key] done: $msg"
} catch {
  Write-JobStatus $key 'error' $_.Exception.Message
  Write-Warning "[$key] $($_.Exception.Message)"; exit 1
}
