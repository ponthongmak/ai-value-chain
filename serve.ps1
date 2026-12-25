<#
  serve.ps1 — private local server for the AI Value Chain Map.

  - Serves the page at http://localhost:8765/
  - /api/chat      in-page chat with the Chat account (Claude streams; Codex / Antigravity reply in one piece)
  - /api/update    manual update: scope all | layer | sector | stock | figures -> queued figures, news and analyses
  - /api/accounts  AI accounts (Claude, Codex, Antigravity): status, sign in / out, which account+model per task
  Every AI runs headless under YOUR own sign-in for that tool (no API key, no stored password).
  Only reachable from this computer (localhost).

  Start:  double-click start.cmd   (or: powershell -NoProfile -ExecutionPolicy Bypass -File serve.ps1)
  Stop:   close the window or press Ctrl+C.
#>
param([int]$Port = 8765, [switch]$NoBrowser,
  # Web pages (besides this server itself) allowed to use this AI bridge, e.g. the GitHub Pages copy of the app.
  # The bridge still only listens on localhost; requests from any other site are refused.
  [string[]]$AllowOrigin = @('https://ponthongmak.github.io'))
# -File passes "a,b" as one string: split it.
$AllowOrigin = @($AllowOrigin | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().TrimEnd('/') } | Where-Object { $_ })
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'tools\common.ps1')

$ChatSystem = @'
You are the research assistant built into a private web page that maps the AI value chain in seven layers (power, chips and manufacturing, servers and networking, data centers and cloud, foundation models, platforms, applications). For each listed company the page shows six 0-100 scores: moat and AI opportunity (judged sub-scores), growth, quality, valuation and momentum (percentile ranks among the page's stocks, from Yahoo Finance figures), plus layer news and an AI analysis.

- Answer in the language the user writes in (Thai or English).
- Be concise and concrete: short paragraphs, bullet lists, numbers with dates. Markdown is fine (bold, lists, links, small tables).
- Each message may begin with [Page context]: what the user is looking at on the page (company, moat score, the page's AI Analysis and technical indicators). Use it, but say so when it may be stale.
- For anything that changes over time (prices, earnings, news, guidance), search the web and link your sources. Never invent numbers or links.
- You are not a licensed financial adviser. Explain evidence, trade-offs and risks; do not tell the user to buy or sell, and do not set price targets of your own.
'@

$Jobs = @{}   # ticker -> Process
$Queue = New-Object System.Collections.Generic.List[string]   # tickers waiting for a free slot
$MaxParallel = 3                                              # Opus runs at the same time
$Base = "http://localhost:$Port/"
$Types = @{ '.html' = 'text/html; charset=utf-8'; '.js' = 'text/javascript; charset=utf-8'; '.css' = 'text/css; charset=utf-8'
  '.json' = 'application/json; charset=utf-8'; '.svg' = 'image/svg+xml'; '.png' = 'image/png'; '.jpg' = 'image/jpeg'; '.ico' = 'image/x-icon'; '.md' = 'text/plain; charset=utf-8' }

function Send-Json($ctx, $obj, [int]$code = 200) {
  $b = $Utf8.GetBytes(($obj | ConvertTo-Json -Depth 8 -Compress))
  $ctx.Response.StatusCode = $code; $ctx.Response.ContentType = 'application/json; charset=utf-8'
  $ctx.Response.Headers['Cache-Control'] = 'no-store'
  $ctx.Response.OutputStream.Write($b, 0, $b.Length); $ctx.Response.Close()
}
function Read-Body($ctx) {
  $sr = New-Object IO.StreamReader($ctx.Request.InputStream, $Utf8)
  $t = $sr.ReadToEnd(); $sr.Close()
  if ($t.Length -gt 200000) { throw 'Request too large' }
  if (-not $t) { return $null }
  return $t | ConvertFrom-Json
}
function Get-JobsState {
  $o = @{}
  if (Test-Path $AiJobs) {
    Get-ChildItem $AiJobs -Filter '*.json' | ForEach-Object {
      try { $j = [IO.File]::ReadAllText($_.FullName, $Utf8) | ConvertFrom-Json } catch { return }
      # A job may have been started here, from the terminal, or by Claude Code: check its PID.
      $alive = $false
      $p = $Jobs[$j.ticker]
      if ($p -and -not $p.HasExited) { $alive = $true }
      elseif ($j.pid) { $alive = [bool](Get-Process -Id $j.pid -ErrorAction SilentlyContinue) }
      if ($j.state -eq 'queued' -and -not $Queue.Contains($j.ticker)) { $j.state = 'error'; $j.message = 'Queued job was dropped (server restarted). Click Update again.' }
      if ($j.state -eq 'running' -and -not $alive) { $j.state = 'error'; $j.message = 'The update process stopped unexpectedly.' }
      $o[$j.ticker] = $j
    }
  }
  return $o
}

function Handle-Static($ctx) {
  $rel = [Uri]::UnescapeDataString($ctx.Request.Url.AbsolutePath.TrimStart('/'))
  if ($rel -eq '') { $rel = 'index.html' }
  $full = [IO.Path]::GetFullPath((Join-Path $AiRoot $rel))
  $ext = [IO.Path]::GetExtension($full).ToLower()
  if (-not $full.StartsWith($AiRoot, [StringComparison]::OrdinalIgnoreCase) -or -not $Types.ContainsKey($ext) -or -not (Test-Path $full -PathType Leaf) -or $rel -match '(^|[\\/])\.') {
    $ctx.Response.StatusCode = 404; $ctx.Response.Close(); return
  }
  $b = [IO.File]::ReadAllBytes($full)
  $ctx.Response.ContentType = $Types[$ext]; $ctx.Response.Headers['Cache-Control'] = 'no-cache'
  $ctx.Response.OutputStream.Write($b, 0, $b.Length); $ctx.Response.Close()
}

$JobOpts = @{}   # job key -> extra args (-Account/-Model) for that job
# The page's view of an update plan (Get-UpdatePlan in tools/common.ps1).
function ConvertTo-PlanView($plan) {
  [ordered]@{ scope = $plan.scope; figures = @($plan.figures).Count; news = @($plan.news); analysis = @($plan.analysis); analysisTotal = $plan.analysisTotal
    judge = @($plan.judge | ForEach-Object { $_.key }); judgeSectors = $plan.judgeSectors; profile = @($plan.profile | ForEach-Object { $_.key }); skipped = @($plan.skipped)
    estimate = $plan.estimate; totalMinutes = $plan.totalMinutes; costly = $plan.costly }
}
# POST /api/update {scope, target, parts, account, model, force, oldest, dryRun, confirm}: expand into queued jobs
# (FUND figures, L1-L7 news, ticker analyses, J-<sector>-<judge> judging, P-<sector> company profiles). scope 'quick' = figures + news.
# Results newer than $FreshDays are skipped unless force (or a stock scope). dryRun returns the plan and its estimate only.
# A costly plan (more than 30 analyses, or more than one sector of judging or profiles) is refused with 409 needConfirm unless confirm is set.
function Handle-Update($ctx) {
  $b = Read-Body $ctx
  $scope = [string]$b.scope; $target = @($b.target | ForEach-Object { "$_" } | Where-Object { $_ })
  if ($scope -notin 'all', 'layer', 'sector', 'stock', 'figures', 'quick') { Send-Json $ctx @{ error = 'Bad scope' } 400; return }
  $acc = Get-Accounts
  $account = [string]$b.account; $model = [string]$b.model
  if ($account -and -not @($acc.profiles | Where-Object { $_.id -eq $account }).Count) { Send-Json $ctx @{ error = 'Unknown account' } 400; return }
  $opts = @(); if ($account) { $opts += @('-Account', $account) }; if ($model) { if ($model -notmatch '^[\w.\-:/]{1,80}$') { Send-Json $ctx @{ error = 'Bad model' } 400; return }; $opts += @('-Model', $model) }
  $parts = @($b.parts | ForEach-Object { "$_" } | Where-Object { $_ -in 'figures', 'news', 'analysis', 'judge', 'profile', 'criteria' })
  # Colour criteria (one light research job per sector), only when asked for: scope all = every sector, sector = those.
  $critKeys = @(if ($parts -contains 'criteria') { $ls = @((Get-LensMap).GetEnumerator() | ForEach-Object { $_.Value } | Select-Object -Unique | Sort-Object)
    if ($scope -eq 'sector') { $ls = @($ls | Where-Object { $target -contains $_ }) }; $ls | ForEach-Object { "C-$_" } })
  $needJudges = $scope -notin 'figures', 'quick' -and (-not $parts.Count -or $parts -contains 'judge')
  $plan = Get-UpdatePlan -Scope $scope -Target $target -Parts $parts -Force:([bool]$b.force) -Judges $(if ($needJudges) { Get-ActiveJudgesCached } else { @() }) -Oldest ([int]$b.oldest)
  $view = ConvertTo-PlanView $plan
  # Only judging was asked for and no chosen judge can run: say why instead of queueing nothing.
  if ($parts.Count -eq 1 -and $parts[0] -eq 'judge' -and -not $b.dryRun -and -not @($plan.judge).Count -and -not @($plan.skipped).Count) {
    $why = @(Get-Judges | Where-Object { Test-PanelOn $_ } | ForEach-Object { $n = Get-LimitNote $_.profile; if ($n) { $n } else { "$($_.model) is not signed in" } }) -join '; '
    Send-Json $ctx @{ error = "No chosen judging model can run now: $why" } 409; return
  }
  if ($b.dryRun) { Send-Json $ctx $view; return }
  if ($plan.costly -and -not $b.confirm) { Send-Json $ctx @{ error = "This update takes $(Format-Minutes $plan.totalMinutes) and many tokens. Confirm to start."; needConfirm = $true; plan = $view } 409; return }

  $queued = @(); $script:AuthSince = Get-Date   # a new request: give signed-out accounts another chance (you may have signed in again)
  if (@($plan.figures).Count) {
    $p = $Jobs['FUND']
    if (-not ($p -and -not $p.HasExited)) {
      Write-JobStatus 'FUND' 'running' 'Starting'
      $fa = $(if ($plan.figuresAll) { @('-All') } else { @('-Ticker', ($plan.figures -join ',')) }) + '-Quiet'
      $Jobs['FUND'] = Start-Process powershell -PassThru -WindowStyle Hidden -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $AiRoot 'tools\fundamentals.ps1')`"") + $fa)
      $queued += 'FUND'
    }
  }
  $judgeOpts = @{}; foreach ($j in @($plan.judge) + @($plan.profile)) { $judgeOpts[$j.key] = $j.args }   # judge and profile jobs carry their own arguments
  foreach ($k in @($plan.news) + @($plan.analysis) + @($plan.judge | ForEach-Object { $_.key }) + @($plan.profile | ForEach-Object { $_.key }) + $critKeys) {
    $p = $Jobs[$k]
    if (($p -and -not $p.HasExited) -or $Queue.Contains($k)) { continue }   # already running or queued: keep its own options
    $who = if ($k -match '^[JP]-') { $null } else { try { Resolve-AiChoice $(if ($k -match '^L[1-7]$') { 'news' } else { 'analysis' }) $account $model } catch { $null } }
    $JobOpts[$k] = if ($k -match '^[JP]-') { $judgeOpts[$k] } else { $opts }; $Queue.Add($k); Write-JobStatus $k 'queued' $(if ($who) { "Queued: $($who.profile.label) $($who.model)" } else { 'Waiting for a free slot' }); $queued += $k
  }
  Start-QueuedJobs
  if ($plan.skipped.Count) { Write-Host "  skipped (still fresh): $($plan.skipped -join ', ')" }
  Send-Json $ctx @{ started = $true; queued = $queued; skipped = @($plan.skipped); totalMinutes = $plan.totalMinutes }
}
# GET /api/update-info: estimates for the Update panel (quick update, analysis and judging options) and how old each part is.
function Handle-UpdateInfo($ctx) {
  $judges = @(Get-ActiveJudgesCached)
  $min = { param($part) [math]::Round((Get-PartStats $part).jobSec / 60, 1) }
  $sizes = @{}; foreach ($e in (Get-LensMap).GetEnumerator()) { $sizes[$e.Value] = [int]$sizes[$e.Value] + 1 }   # stocks per sector (profile time)
  Send-Json $ctx ([ordered]@{
    quick = ConvertTo-PlanView (Get-UpdatePlan -Scope quick)
    analysisOldest = ConvertTo-PlanView (Get-UpdatePlan -Scope all -Parts analysis -Oldest $CostlyLimit.analysis)
    analysisAll = ConvertTo-PlanView (Get-UpdatePlan -Scope all -Parts analysis -Force)
    judgeAll = ConvertTo-PlanView (Get-UpdatePlan -Scope all -Parts judge -Force -Judges $judges)
    profileAll = ConvertTo-PlanView (Get-UpdatePlan -Scope all -Parts profile -Force)
    profileSteps = @((Get-PanelView).profileSteps); limits = (Get-LimitUntil)
    sectorSizes = $sizes
    jobMinutes = [ordered]@{ news = (& $min 'news'); analysis = (& $min 'analysis'); judge = (& $min 'judge'); profileStock = (& $min 'profile') }
    jobsAtOnce = $JobsAtOnce; judges = @($judges | ForEach-Object { $_.model }); oldestLimit = $CostlyLimit.analysis
    freshDays = $FreshDays; freshness = (Get-Freshness)
  })
}
# Signed-in judges, cached for a minute (status checks run each CLI).
$JudgeCache = @{ at = [datetime]::MinValue; data = @() }
function Get-ActiveJudgesCached {
  if (((Get-Date) - $JudgeCache.at).TotalSeconds -gt 60) { $JudgeCache.data = @(Get-ActiveJudges); $JudgeCache.at = Get-Date }
  $lim = Get-AccountLimits   # read every time: a judge can run out of usage within the minute
  return @($JudgeCache.data | Where-Object { -not $lim.ContainsKey([string]$_.profile) })
}
# The judging panel and profile steps as the page shows them: every member, on or off.
function Get-PanelView {
  @{ judges = @(Get-Judges | ForEach-Object { [ordered]@{ profile = $_.profile; model = $_.model; effort = $_.effort; weight = $_.weight; on = (Test-PanelOn $_) } })
    profileSteps = @(Get-ProfileSteps | ForEach-Object { [ordered]@{ role = $_.role; profile = $_.profile; model = $_.model; effort = $_.effort; on = (Test-PanelOn $_) } }) }
}
# GET /api/accounts: profiles, status, models, task choices. POST: {action: save|add|remove|login|logout, ...}
$StatusCache = @{ at = [datetime]::MinValue; data = $null }
function Handle-Accounts($ctx) {
  $acc = Get-Accounts
  if ($ctx.Request.HttpMethod -eq 'GET') {
    if (((Get-Date) - $StatusCache.at).TotalSeconds -gt 60 -or $ctx.Request.QueryString['refresh']) {
      $StatusCache.data = @{ status = @($acc.profiles | ForEach-Object { Get-ProfileStatus $_ }); models = @{ claude = Get-ProviderModels 'claude'; codex = Get-ProviderModels 'codex'; antigravity = Get-ProviderModels 'antigravity' } }
      $StatusCache.at = Get-Date
    }
    $pv = Get-PanelView
    Send-Json $ctx @{ profiles = $acc.profiles; tasks = $acc.tasks; judges = @($pv.judges); profileSteps = @($pv.profileSteps); limits = (Get-LimitUntil); status = $StatusCache.data.status; models = $StatusCache.data.models }; return
  }
  $b = Read-Body $ctx
  switch ([string]$b.action) {
    'save' {
      foreach ($t in 'analysis', 'news', 'chat') { $c = $b.tasks.$t; if ($c -and @($acc.profiles | Where-Object { $_.id -eq $c.profile }).Count -and ([string]$c.model) -match '^[\w.\-:/]{0,80}$') { $acc.tasks.$t = [pscustomobject]@{ profile = [string]$c.profile; model = [string]$c.model } } }
      Save-Accounts $acc; Send-Json $ctx @{ ok = $true }
    }
    # Models of the judging panel and the profile steps: {judges|profileSteps: [{profile or role, model, on}]}; at least one stays on.
    'savePanel' {
      $pv = Get-PanelView
      foreach ($set in 'judges', 'profileSteps') {
        if (-not $b.PSObject.Properties[$set]) { continue }
        $id = if ($set -eq 'judges') { 'profile' } else { 'role' }
        $rows = @($pv[$set] | ForEach-Object { $cur = $_; $new = @($b.$set | Where-Object { $_.$id -eq $cur[$id] })[0]
          if ($new) { if (([string]$new.model) -match '^[\w.\-:/]{1,80}$') { $cur.model = [string]$new.model }; $cur.on = [bool]$new.on }
          [pscustomobject]$cur })
        if (-not @($rows | Where-Object { $_.on }).Count) { Send-Json $ctx @{ error = 'Keep at least one model on.' } 400; return }
        $acc | Add-Member -NotePropertyName $set -NotePropertyValue $rows -Force
      }
      Save-Accounts $acc; $JudgeCache.at = [datetime]::MinValue; Send-Json $ctx @{ ok = $true }
    }
    'add' {
      $prov = [string]$b.provider; $label = ([string]$b.label).Trim()
      if ($prov -notin 'claude', 'codex' -or -not $label -or $label.Length -gt 40) { Send-Json $ctx @{ error = 'Choose Claude or Codex and a short name (Antigravity uses the account signed in to Antigravity).' } 400; return }
      $id = "$prov-" + ([guid]::NewGuid().ToString('N').Substring(0, 6))
      $dir = Join-Path $env:USERPROFILE ".ai-value-chain\profiles\$id"; New-Item -ItemType Directory -Force $dir | Out-Null
      $acc.profiles = @($acc.profiles) + [pscustomobject]@{ id = $id; provider = $prov; label = $label; configDir = $dir }
      Save-Accounts $acc; $StatusCache.at = [datetime]::MinValue; Send-Json $ctx @{ ok = $true; id = $id }
    }
    'remove' {
      $id = [string]$b.id
      if ($id -in 'claude', 'codex', 'antigravity') { Send-Json $ctx @{ error = 'Built-in accounts cannot be removed.' } 400; return }
      if (@($acc.tasks.PSObject.Properties | Where-Object { $_.Value.profile -eq $id }).Count) { Send-Json $ctx @{ error = 'This account is still chosen for a task.' } 400; return }
      $acc.profiles = @($acc.profiles | Where-Object { $_.id -ne $id }); Save-Accounts $acc; $StatusCache.at = [datetime]::MinValue; Send-Json $ctx @{ ok = $true }
    }
    { $_ -in 'login', 'logout' } {
      $prof = @($acc.profiles | Where-Object { $_.id -eq [string]$b.id })[0]
      if (-not $prof) { Send-Json $ctx @{ error = 'Unknown account' } 400; return }
      $exe = Find-AiExe $prof.provider
      if (-not $exe) { Send-Json $ctx @{ error = "$($prof.provider) is not installed" } 400; return }
      # Opens a visible window: the provider's own sign-in (in your browser). This app never sees a password.
      # Codex uses --device-auth (a link + one-time code): its default sign-in needs local port 1455,
      # which Windows often reserves (Hyper-V / WSL / Docker), giving "os error 10013".
      $sub = @{ claude = @{ login = 'auth login'; logout = 'auth logout' }; codex = @{ login = 'login --device-auth'; logout = 'logout' }; antigravity = @{ login = ''; logout = '' } }[$prof.provider][$b.action]
      if ($prof.provider -eq 'antigravity' -and $b.action -eq 'logout') { Send-Json $ctx @{ error = 'Sign out of Google inside the Antigravity app.' } 400; return }
      $set = (Get-ProfileEnv $prof).GetEnumerator() | ForEach-Object { "set `"$($_.Key)=$($_.Value)`" && " }
      Start-Process cmd -ArgumentList '/k', "title $($prof.label) $($b.action) && $($set -join '')`"$exe`" $sub"
      $StatusCache.at = [datetime]::MinValue; Send-Json $ctx @{ ok = $true }
    }
    default { Send-Json $ctx @{ error = 'Unknown action' } 400 }
  }
}
# Start queued AI jobs while fewer than $MaxParallel are running (also called every 2 s by the main loop).
# Keys: L1..L7 = layer news (news.ps1), anything else = a stock's analysis (analyze.ps1).
$AuthSince = Get-Date   # sign-in failures after this time make the server skip that account's queued jobs
function Get-OptAccount([string]$k) { $o = @($JobOpts[$k]); $i = [array]::IndexOf($o, '-Account'); if ($i -ge 0 -and $i + 1 -lt $o.Count) { [string]$o[$i + 1] } else { '' } }
function Start-QueuedJobs {
  if ($Queue.Count -eq 0) { return }
  # Count from the status files (PID-checked), so jobs started before a server restart are included.
  # GetEnumerator, not .Values/.Keys: job keys are tickers, and a ticker could shadow those properties.
  $state = @((Get-JobsState).GetEnumerator() | ForEach-Object { $_.Value })
  $running = @($state | Where-Object { $_.ticker -ne 'FUND' -and $_.state -eq 'running' }).Count
  $dead = @{}
  foreach ($j in $state) {
    if ($j.state -eq 'error' -and (Test-AuthError ([string]$j.message)) -and $j.at -and ([datetime]$j.at).ToUniversalTime() -gt $AuthSince.ToUniversalTime()) {
      $p = Get-JobProvider $j.ticker (Get-OptAccount $j.ticker) ''; if ($p) { $dead[$p] = $true } }
  }
  while ($Queue.Count -gt 0 -and $running -lt $MaxParallel) {
    $t = $Queue[0]; $Queue.RemoveAt(0)
    # Analyses and news switch to another signed-in account by themselves; a judge only uses its own account.
    $p = Get-JobProvider $t (Get-OptAccount $t) ''
    if ($t -match '^J-' -and $p -and $dead.ContainsKey($p)) { Write-JobStatus $t 'error' "$($SignInHint[$p]) sign-in expired: open AI accounts, $($SignInHint[$p]), Sign in. Then update again."; continue }
    if ($t -match '^J-[a-z]+-(.+)$' -and ($note = Get-LimitNote $Matches[1])) { Write-JobStatus $t 'skipped' "$note; the other judges carry on. Score this sector again after that."; continue }
    Write-JobStatus $t 'running' 'Starting'
    if ($t -match '^J-') { $script = Join-Path $AiRoot 'tools\judge.ps1'; $jobArgs = @() }
    elseif ($t -match '^P-') { $script = Join-Path $AiRoot 'tools\profile.ps1'; $jobArgs = @() }
    elseif ($t -match '^C-(\w+)$') { $script = Join-Path $AiRoot 'tools\criteria.ps1'; $jobArgs = @('-Sector', $Matches[1]) }
    elseif ($t -match '^L([1-7])$') { $script = Join-Path $AiRoot 'tools\news.ps1'; $jobArgs = @('-Layer', $Matches[1]) }
    else { $script = Join-Path $AiRoot 'tools\analyze.ps1'; $jobArgs = @('-Ticker', $t) }
    $jobArgs += @($JobOpts[$t] | Where-Object { $_ })
    $Jobs[$t] = Start-Process powershell -PassThru -WindowStyle Hidden -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$script`"") + $jobArgs)
    Write-Host "  $(Split-Path -Leaf $script) $t started (pid $($Jobs[$t].Id)), $($Queue.Count) queued"
    $running++
  }
}

function Write-Line($ctx, $obj) {
  $b = $Utf8.GetBytes((($obj | ConvertTo-Json -Depth 5 -Compress) + "`n"))
  $ctx.Response.OutputStream.Write($b, 0, $b.Length); $ctx.Response.OutputStream.Flush()
}

function Handle-Chat($ctx) {
  $body = Read-Body $ctx
  $msg = [string]$body.message
  if (-not $msg.Trim() -or $msg.Length -gt 12000) { Send-Json $ctx @{ error = 'Message is empty or too long' } 400; return }
  $sid = [string]$body.sessionId
  if ($sid -and $sid -notmatch '^[0-9a-fA-F-]{36}$') { $sid = '' }
  $ctxText = [string]$body.context
  if ($ctxText.Length -gt 20000) { $ctxText = $ctxText.Substring(0, 20000) }
  $prompt = if ($ctxText) { "[Page context]`n$ctxText`n[/Page context]`n`n$msg" } else { $msg }
  $who = Resolve-AiChoice 'chat' '' ''

  $ctx.Response.ContentType = 'application/x-ndjson; charset=utf-8'
  $ctx.Response.Headers['Cache-Control'] = 'no-store'
  $ctx.Response.SendChunked = $true
  if ($who.profile.provider -ne 'claude') {
    # Codex / Antigravity: one reply (no token streaming); the conversation id continues the chat.
    try {
      Write-Line $ctx @{ type = 'tool'; name = 'Thinking'; detail = "$($who.profile.label) $($who.model)" }
      $r = Invoke-AI -Task chat -Prompt $prompt -System $ChatSystem -SessionId $sid
      Write-Line $ctx @{ type = 'text'; text = $r.text }
      Write-Line $ctx @{ type = 'done'; sessionId = $r.sessionId; provider = $r.provider; model = $r.model }
    } catch { try { Write-Line $ctx @{ type = 'error'; message = $_.Exception.Message } } catch {} }
    finally { try { $ctx.Response.Close() } catch {} }
    return
  }
  $cArgs = @('-p', '--output-format', 'stream-json', '--verbose', '--include-partial-messages',
    '--tools', 'WebSearch,WebFetch', '--allowedTools', 'WebSearch,WebFetch', '--permission-prompts', 'none',
    '--system-prompt', $ChatSystem)
  if ($who.model) { $cArgs += @('--model', $who.model) }
  if ($sid) { $cArgs += @('--resume', $sid) }
  $p = $null
  try {
    $p = Start-AiProcess (Find-AiExe 'claude') $cArgs $prompt (Get-ProfileEnv $who.profile)
    $sawDelta = $false
    while ($null -ne ($line = $p.StandardOutput.ReadLine())) {
      if (-not $line.StartsWith('{')) { continue }
      try { $ev = $line | ConvertFrom-Json } catch { continue }
      switch ($ev.type) {
        'stream_event' {
          $e = $ev.event
          if ($e.type -eq 'content_block_delta' -and $e.delta.type -eq 'text_delta') { $sawDelta = $true; Write-Line $ctx @{ type = 'text'; text = $e.delta.text } }
        }
        'assistant' {
          foreach ($blk in $ev.message.content) {
            if ($blk.type -eq 'text' -and -not $sawDelta) { Write-Line $ctx @{ type = 'text'; text = $blk.text } }
            elseif ($blk.type -eq 'tool_use' -or $blk.type -eq 'server_tool_use') {
              $q = if ($blk.input.query) { $blk.input.query } elseif ($blk.input.url) { $blk.input.url } else { '' }
              Write-Line $ctx @{ type = 'tool'; name = $blk.name; detail = $q }
            }
          }
          $sawDelta = $false
        }
        'result' {
          if ($ev.is_error) { Write-Line $ctx @{ type = 'error'; message = [string]$ev.result } }
          else { Write-Line $ctx @{ type = 'done'; sessionId = $ev.session_id; costUsd = $ev.total_cost_usd; provider = 'claude'; model = $who.model } }
        }
      }
    }
    $p.WaitForExit()
  } catch {
    try { Write-Line $ctx @{ type = 'error'; message = $_.Exception.Message } } catch {}
  } finally {
    if ($p -and -not $p.HasExited) { try { $p.Kill() } catch {} }
    try { $ctx.Response.Close() } catch {}
  }
}

# ---------------------------------------------------------------- main loop
$auth = Get-ClaudeAuth
$listener = New-Object Net.HttpListener
$listener.Prefixes.Add($Base)
$listener.Start()
Write-Host ''
Write-Host "  AI Value Chain Map  ->  $Base" -ForegroundColor Cyan
Write-Host "  Claude Code CLI:  $(if ($auth.path) { $auth.path } else { 'NOT FOUND' })"
if (-not $auth.loggedIn) {
  Write-Host '  Claude Code is not signed in, so chat and Update will fail.' -ForegroundColor Yellow
  Write-Host "  Sign in once with:  & `"$($auth.path)`" auth login" -ForegroundColor Yellow
}
Write-Host '  Press Ctrl+C or close this window to stop.'
Write-Host ''
if (-not $NoBrowser) { Start-Process $Base }

try {
  while ($listener.IsListening) {
    # Wait in short slices so queued jobs start even when no page is open (and Ctrl+C works).
    $pending = $listener.GetContextAsync()
    while (-not $pending.Wait(2000)) { try { Start-QueuedJobs } catch { Write-Warning $_.Exception.Message } }
    $ctx = $pending.Result
    $req = $ctx.Request
    try {
      # Private use only: accept requests addressed to this machine, from this page or an allowed copy of it (GitHub Pages).
      $hostOk = $req.UserHostName -match "^(localhost|127\.0\.0\.1):$Port$"
      $origin = $req.Headers['Origin']
      $remote = $origin -and ($AllowOrigin -contains $origin)
      $originOk = (-not $origin) -or ($origin -in "http://localhost:$Port", "http://127.0.0.1:$Port") -or $remote
      if (-not $hostOk -or -not $originOk) { $ctx.Response.StatusCode = 403; $ctx.Response.Close(); continue }
      if ($remote) {
        # CORS for the hosted page; Allow-Private-Network is Chrome's rule for public pages calling localhost.
        $ctx.Response.Headers['Access-Control-Allow-Origin'] = $origin
        $ctx.Response.Headers['Vary'] = 'Origin'
        $ctx.Response.Headers['Access-Control-Allow-Private-Network'] = 'true'
      }
      if ($req.HttpMethod -eq 'OPTIONS') {
        if (-not $remote) { $ctx.Response.StatusCode = 403; $ctx.Response.Close(); continue }
        $ctx.Response.Headers['Access-Control-Allow-Methods'] = 'GET, POST'
        $ctx.Response.Headers['Access-Control-Allow-Headers'] = 'Content-Type, X-AI-Map'
        $ctx.Response.Headers['Access-Control-Max-Age'] = '600'
        $ctx.Response.StatusCode = 204; $ctx.Response.Close(); continue
      }
      $path = $req.Url.AbsolutePath
      if ($path.StartsWith('/api/')) {
        if ($req.HttpMethod -eq 'POST' -and $req.Headers['X-AI-Map'] -ne '1') { Send-Json $ctx @{ error = 'Forbidden' } 403; continue }
        switch ("$($req.HttpMethod) $path") {
          'GET /api/status' {
            $a = Get-ClaudeAuth; $acc = Get-Accounts
            $lbl = { param($t) $c = $acc.tasks.$t; $pr = @($acc.profiles | Where-Object { $_.id -eq $c.profile })[0]; (@($pr.label, $c.model) | Where-Object { $_ }) -join ' - ' }
            Send-Json $ctx @{ ok = $true; claudeFound = $a.found; loggedIn = $(if ((Resolve-AiChoice 'chat' '' '').profile.provider -eq 'claude') { $a.loggedIn } else { $true }); chatModel = (& $lbl 'chat'); chatProvider = (Resolve-AiChoice 'chat' '' '').profile.provider; analysisModel = (& $lbl 'analysis'); newsModel = (& $lbl 'news'); jobs = (Get-JobsState); tickers = @(Get-AllTickers) }
          }
          'GET /api/jobs' { Start-QueuedJobs; Send-Json $ctx (Get-JobsState) }
          'POST /api/update' { Handle-Update $ctx }
          'GET /api/update-info' { Handle-UpdateInfo $ctx }
          'GET /api/accounts' { Handle-Accounts $ctx }
          'POST /api/accounts' { Handle-Accounts $ctx }
          'POST /api/chat' { Write-Host "  chat ($($req.ContentLength64) bytes)"; Handle-Chat $ctx }
          default { Send-Json $ctx @{ error = 'Not found' } 404 }
        }
      } elseif ($req.HttpMethod -eq 'GET') { Handle-Static $ctx }
      else { $ctx.Response.StatusCode = 405; $ctx.Response.Close() }
    } catch {
      Write-Warning $_.Exception.Message
      try { Send-Json $ctx @{ error = $_.Exception.Message } 500 } catch {}
    }
  }
} finally { $listener.Stop() }
