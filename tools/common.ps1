# common.ps1 — shared helpers for the AI Analysis tools (dot-source this file).
# Everything here runs Claude Code headless (`claude -p`) under YOUR Claude Code login.
# No API key is used or stored.

$Global:AiRoot = Split-Path -Parent $PSScriptRoot
$Global:AiHtml = Join-Path $AiRoot 'index.html'
$Global:AiDir  = Join-Path $AiRoot 'analysis'
$Global:AiJobs = Join-Path $AiDir '.jobs'

# Models. Change here if you want a different one.
$Global:AnalysisModel = 'claude-opus-5-5'    # deep per-stock evaluation
$Global:ChatModel     = 'claude-sonnet-5-5'  # in-page chat
$Global:NewsModel     = 'claude-sonnet-5-5'  # layer and stock news

$Global:Utf8 = New-Object Text.UTF8Encoding $false
$Global:NewsDir = Join-Path $AiRoot 'news'
$Global:DataDir = Join-Path $AiRoot 'data'

# ------------------------------------------------------------------ update planning (shared by update.ps1 and serve.ps1)
# Quick updates: figures (no AI) + news (light AI). Costly updates: AI analysis and AI judgment.
# Results newer than $FreshDays are skipped (a stock update, the figures scope or -Force always reruns).
$Global:FreshDays = @{ figures = 7; news = 1; analysis = 1; judge = 30; profile = 90 }
# A run bigger than this needs -Yes (terminal) or two confirmations (page): it takes hours and many tokens.
$Global:CostlyLimit = @{ analysis = 30; judgeSectors = 1; profileSectors = 1 }
$Global:JobsAtOnce = 3
# Seconds per job until real durations are saved (from past logs); figures = seconds per stock.
$Global:DefaultJobSec = @{ figures = 3.2; news = 300; analysis = 500; judge = 480; profile = 150 }   # profile = seconds per stock (3 model calls per round of 5)
$Global:PartWeight = @{ figures = 'none'; news = 'light'; analysis = 'heavy'; judge = 'heavy'; profile = 'heavy' }
# Company profiles (plain-language "What the company does"): three models in turn, one sector per job.
# Override in ai-accounts.json "profileSteps". A step whose account is not signed in is skipped.
$Global:DefaultProfileSteps = @(
  [ordered]@{ role = 'draft'; profile = 'codex'; model = 'gpt-6.2-astra'; effort = 'medium' },
  [ordered]@{ role = 'revise'; profile = 'claude'; model = 'claude-opus-5-5'; effort = 'high' },
  [ordered]@{ role = 'check'; profile = 'antigravity'; model = 'gemini-4-neon-high'; effort = '' })

# Result file of a job key: FUND = figures, L1-L7 = news, J-<sector>-<judge> = judge run, P-<sector> = company profiles,
# anything else = a stock's analysis.
function Get-ResultFile([string]$key) {
  if ($key -eq 'FUND') { return Join-Path $DataDir 'fundamentals.json' }
  if ($key -match '^L[1-7]$') { return Join-Path $NewsDir "$key.json" }
  if ($key -match '^J-([a-z]+)-(.+)$') { return Join-Path $DataDir "judge\$($Matches[1])-$($Matches[2]).json" }
  if ($key -match '^P-([a-z]+)$') { return Join-Path $DataDir "profiles\$($Matches[1]).json" }
  return Join-Path $AiDir "$key.json"
}
function Get-JobPart([string]$key) { if ($key -eq 'FUND') { 'figures' } elseif ($key -match '^L[1-7]$') { 'news' } elseif ($key -match '^J-') { 'judge' } elseif ($key -match '^P-') { 'profile' } elseif ($key -match '^C-') { 'criteria' } else { 'analysis' } }
# The first few KB of a file: time stamps, durationSec and tokens sit near the top of every result file,
# and reading whole files from Google Drive is slow.
function Read-Head([string]$path, [int]$bytes = 4096) {
  $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
  try { $buf = New-Object byte[] ([math]::Min($bytes, $fs.Length)); [void]$fs.Read($buf, 0, $buf.Length); return $Utf8.GetString($buf) } finally { $fs.Close() }
}
# Head of a result file, cached until the file changes (the bridge asks for these often).
$Global:HeadCache = @{}
function Get-ResultHead([string]$path) {
  $fi = [IO.FileInfo]$path
  if (-not $fi.Exists) { return $null }
  $c = $HeadCache[$path]
  if ($c -and $c.mt -eq $fi.LastWriteTimeUtc) { return $c.text }
  $t = Read-Head $path; $HeadCache[$path] = @{ mt = $fi.LastWriteTimeUtc; text = $t }
  return $t
}
# Age in days of a job's last result; very large when there is none. Reads only the time stamp (no full JSON parse).
function Get-ResultAgeDays([string]$key) {
  try {
    $t = Get-ResultHead (Get-ResultFile $key)
    if (-not $t) { return [double]::MaxValue }
    $m = [regex]::Match($t, '"(?:generatedAt|fetchedAt)"\s*:\s*"([^"]+)"')
    if (-not $m.Success) { return [double]::MaxValue }
    return ((Get-Date).ToUniversalTime() - ([datetime]$m.Groups[1].Value).ToUniversalTime()).TotalDays
  } catch { return [double]::MaxValue }
}
function Test-Fresh([string]$key) { return (Get-ResultAgeDays $key) -lt $FreshDays[(Get-JobPart $key)] }

# Were a judge's saved scores given by the model chosen now? Scores from another model version do not count as fresh.
function Test-JudgeModel([string]$key, [string]$model) {
  if (-not $model) { return $true }
  $t = Get-ResultHead (Get-ResultFile $key); if (-not $t) { return $false }
  return [regex]::Match($t, '"model"\s*:\s*"([^"]*)"').Groups[1].Value -eq $model
}

# Median seconds per job and average tokens per job from saved results (durationSec / tokens), with fallbacks.
$Global:PartStatsCache = @{}
function Get-PartStats([string]$part) {
  if ($PartStatsCache.ContainsKey($part) -and ((Get-Date) - $PartStatsCache[$part].at).TotalSeconds -lt 60) { return $PartStatsCache[$part] }
  $files = switch ($part) {
    'analysis' { Get-ChildItem $AiDir -Filter *.json -File -ErrorAction SilentlyContinue }
    'news' { Get-ChildItem $NewsDir -Filter 'L*.json' -File -ErrorAction SilentlyContinue }
    'judge' { Get-ChildItem (Join-Path $DataDir 'judge') -Filter *.json -File -ErrorAction SilentlyContinue }
    'profile' { Get-ChildItem (Join-Path $DataDir 'profiles') -Filter *.json -File -ErrorAction SilentlyContinue }
    default { @() }
  }
  $secs = @(); $toks = @()
  foreach ($f in $files) {
    $t = Get-ResultHead $f.FullName
    $m = [regex]::Match($t, $(if ($part -eq 'profile') { '"secPerStock"\s*:\s*(\d+(?:\.\d+)?)' } else { '"durationSec"\s*:\s*(\d+(?:\.\d+)?)' })); if ($m.Success) { $secs += [double]$m.Groups[1].Value }
    $m = [regex]::Match($t, '"tokens"\s*:\s*(\d+)'); if ($m.Success) { $toks += [double]$m.Groups[1].Value }
  }
  $med = if ($secs.Count) { $s = @($secs | Sort-Object); $s[[int][math]::Floor($s.Count / 2)] } else { $DefaultJobSec[$part] }
  $r = @{ at = Get-Date; jobSec = [double]$med; measured = $secs.Count; tokens = $(if ($toks.Count) { [int](($toks | Measure-Object -Average).Average) } else { $null }) }
  $PartStatsCache[$part] = $r
  return $r
}
# Wall-clock minutes for $n jobs of one part ($JobsAtOnce at a time; figures run as one job, a few seconds per stock).
function Get-PartMinutes([string]$part, [int]$n) {
  if ($n -le 0) { return 0 }
  $st = Get-PartStats $part
  $sec = if ($part -eq 'figures') { [math]::Max(30, $n * $st.jobSec) } else { [math]::Ceiling($n / $JobsAtOnce) * $st.jobSec }
  return [int][math]::Ceiling($sec / 60)
}

<#
  Get-UpdatePlan: expand a scope into jobs. Scopes: all | layer | sector | stock | figures | quick (= figures + news, everything).
  Returns figures (tickers; FUND job), figuresAll, news (L keys), analysis (tickers, oldest first), judge (@{key; args}),
  judgeSectors, analysisTotal (before -Oldest), skipped (fresh keys), estimate (per part), costly (needs confirmation).
#>
function Get-UpdatePlan([string]$Scope = 'all', [string[]]$Target, [string[]]$Parts, [switch]$Force, $Judges, [int]$Oldest = 0) {
  $Target = @($Target | ForEach-Object { "$_" -split '[,\s]+' } | Where-Object { $_ })
  $all = Get-AllTickers; $layers = Get-Layers; $lensMap = Get-LensMap
  switch ($Scope) {
    'layer'   { $lays = @($Target | Where-Object { $_ -match '^[1-7]$' } | ForEach-Object { [int]$_ }); $tick = @($layers | Where-Object { $lays -contains $_.n } | ForEach-Object { $_.tickers } | Select-Object -Unique) }
    'sector'  { $tick = @($all | Where-Object { $Target -contains $lensMap[$_] }); $lays = @($layers | Where-Object { @($_.tickers | Where-Object { $tick -contains $_ }).Count } | ForEach-Object { $_.n }) }
    'stock'   { $tick = @($Target | ForEach-Object { $_.ToUpper() } | Where-Object { $all -contains $_ }); $lays = @() }
    'figures' { $tick = if ($Target.Count) { @($Target | ForEach-Object { $_.ToUpper() } | Where-Object { $all -contains $_ }) } else { $all }; $lays = @() }
    default   { $tick = $all; $lays = 1..7 }   # all, quick
  }
  $want = if ($Scope -eq 'figures') { @('figures') } elseif ($Scope -eq 'quick') { @('figures', 'news') }
          elseif ($Parts) { @($Parts | ForEach-Object { "$_" -split ',' } | Where-Object { $_ }) } else { @('figures', 'news', 'analysis', 'judge', 'profile') }
  if ($Scope -eq 'stock') { $want = @($want | Where-Object { $_ -ne 'news' }) }
  $skipFresh = -not $Force -and $Scope -ne 'stock'
  $skipped = @()

  $fig = @(); $figAll = $false
  if ($want -contains 'figures' -and $tick.Count) {
    if ($skipFresh -and $Scope -ne 'figures' -and (Test-Fresh 'FUND')) { $skipped += 'FUND' } else { $fig = $tick; $figAll = $tick.Count -eq $all.Count }
  }
  $news = @(if ($want -contains 'news') { $lays | ForEach-Object { "L$_" } })
  if ($skipFresh) { $news = @($news | Where-Object { if (Test-Fresh $_) { $skipped += $_; $false } else { $true } }) }

  $ana = @()
  if ($want -contains 'analysis') {
    $aged = @($tick | ForEach-Object { [pscustomobject]@{ t = $_; age = (Get-ResultAgeDays $_) } } | Sort-Object @{ e = 'age'; Descending = $true }, t)
    if ($skipFresh) { $aged = @($aged | Where-Object { if ($_.age -lt $FreshDays.analysis) { $skipped += $_.t; $false } else { $true } }) }
    $ana = @($aged | ForEach-Object { $_.t })
  }
  $anaTotal = $ana.Count
  if ($Oldest -gt 0 -and $ana.Count -gt $Oldest) { $ana = @($ana[0..($Oldest - 1)]) }

  $judge = @()
  if ($want -contains 'judge') {
    $lenses = @($tick | ForEach-Object { $lensMap[$_] } | Where-Object { $_ } | Select-Object -Unique)
    foreach ($l in $lenses) { foreach ($j in @($Judges)) {
      $k = "J-$l-$($j.profile)"
      if ($skipFresh -and (Test-Fresh $k) -and (Test-JudgeModel $k $j.model)) { $skipped += $k; continue }
      $judge += @{ key = $k; args = @('-Sector', $l, '-Judge', $j.profile) + $(if ($Scope -eq 'stock') { @('-Ticker', ($tick -join ',')) } else { @() }) }
    } }
  }
  $jSectors = @($judge | ForEach-Object { ($_.key -split '-')[1] } | Select-Object -Unique).Count

  # Company profiles: one job per sector (three models in turn inside the job).
  $prof = @()
  if ($want -contains 'profile') {
    foreach ($l in @($tick | ForEach-Object { $lensMap[$_] } | Where-Object { $_ } | Select-Object -Unique | Sort-Object)) {
      $k = "P-$l"
      if ($skipFresh -and (Test-Fresh $k)) { $skipped += $k; continue }
      $prof += @{ key = $k; args = @('-Sector', $l) + $(if ($Scope -eq 'stock') { @('-Ticker', ($tick -join ',')) } else { @() }) }
    }
  }

  $est = [ordered]@{}
  $counts = [ordered]@{ figures = $fig.Count; news = $news.Count; analysis = $ana.Count; judge = $judge.Count; profile = $prof.Count }
  foreach ($p in $counts.Keys) { if ($counts[$p]) { $st = Get-PartStats $p; $est[$p] = [ordered]@{ jobs = $counts[$p]; minutes = (Get-PartMinutes $p $counts[$p]); weight = $PartWeight[$p]; tokensPerJob = $st.tokens; measured = $st.measured } } }
  # Profile jobs differ in size (4 to 30+ stocks): time = stocks x seconds per stock, $JobsAtOnce sectors at a time,
  # but never less than the biggest sector.
  if ($est.Contains('profile')) {
    $sizes = @($prof | ForEach-Object { $l = $_.args[1]; @($tick | Where-Object { $lensMap[$_] -eq $l }).Count })
    $sec = (Get-PartStats 'profile').jobSec; $sum = ($sizes | Measure-Object -Sum).Sum; $max = ($sizes | Measure-Object -Maximum).Maximum
    $est.profile.minutes = [int][math]::Ceiling([math]::Max($sum * $sec / $JobsAtOnce, $max * $sec) / 60)
    $est.profile.stocks = [int]$sum
  }
  # figures run alongside the AI jobs, so the total is the AI time (or the figures time if there is no AI work)
  $aiMin = @('news', 'analysis', 'judge', 'profile' | ForEach-Object { if ($est.Contains($_)) { $est[$_].minutes } else { 0 } } | Measure-Object -Sum).Sum
  $total = [math]::Max([int]$aiMin, $(if ($est.Contains('figures')) { $est.figures.minutes } else { 0 }))
  [pscustomobject]@{
    scope = $Scope; tickers = $tick; figures = $fig; figuresAll = $figAll; news = $news; analysis = $ana; analysisTotal = $anaTotal
    judge = $judge; judgeSectors = $jSectors; profile = $prof; skipped = $skipped; estimate = $est; totalMinutes = $total
    costly = ($ana.Count -gt $CostlyLimit.analysis) -or ($jSectors -gt $CostlyLimit.judgeSectors) -or ($prof.Count -gt $CostlyLimit.profileSectors)
  }
}
# Age of the oldest result per part (days), for "last updated" notes.
function Get-Freshness {
  $all = Get-AllTickers
  $old = { param($keys) $a = @($keys | ForEach-Object { Get-ResultAgeDays $_ } | Where-Object { $_ -lt [double]::MaxValue }); if ($a.Count) { [math]::Round(($a | Measure-Object -Maximum).Maximum, 1) } else { $null } }
  $jf = @(Get-ChildItem (Join-Path $DataDir 'judge') -Filter *.json -File -ErrorAction SilentlyContinue | ForEach-Object { "J-$($_.BaseName)" })
  $pf = @((Get-LensMap).GetEnumerator() | ForEach-Object { "P-$($_.Value)" } | Select-Object -Unique)
  $f = Get-ResultAgeDays 'FUND'
  [ordered]@{
    figures = $(if ($f -lt [double]::MaxValue) { [math]::Round($f, 1) } else { $null })
    news = (& $old @(1..7 | ForEach-Object { "L$_" })); analysis = (& $old $all); judge = (& $old $jf); profile = (& $old $pf)
    missingProfiles = @($pf | Where-Object { -not (Test-Path (Get-ResultFile $_)) }).Count
    missingAnalyses = @($all | Where-Object { -not (Test-Path (Get-ResultFile $_)) }).Count
  }
}
function Format-Minutes([int]$m) { if ($m -lt 60) { "~$m min" } else { "~{0:0.#} h" -f ($m / 60) } }

# TradingView symbol (NASDAQ:NVDA, EURONEXT:SU, KRX:000660) -> Yahoo symbol (NVDA, SU.PA, 000660.KS).
function ConvertTo-YahooSymbol([string]$s) {
  if ($s -notmatch ':') { return $s }
  $ex, $tk = $s.Split(':', 2)
  switch ($ex.ToUpper()) {
    'EURONEXT' { return "$tk.PA" }
    'KRX'      { return "$tk.KS" }
    'TWSE'     { return "$tk.TW" }
    'TSE'      { return "$tk.T" }
    'HKEX'     { return "$tk.HK" }
    'LSE'      { return "$tk.L" }
    'XETR'     { return "$tk.DE" }
    'SET'      { return "$tk.BK" }
    default    { return $tk }
  }
}

# The page's HTML (CO, LAYERS, OPP, MIX tables), cached until index.html changes: it is 400+ KB and read for every stock.
$Global:PageHtmlCache = @{ mt = $null; text = $null }
function Get-PageHtml {
  $mt = ([IO.FileInfo]$AiHtml).LastWriteTimeUtc
  if ($PageHtmlCache.mt -ne $mt) { $PageHtmlCache.text = [IO.File]::ReadAllText($AiHtml, $Utf8); $PageHtmlCache.mt = $mt }
  return $PageHtmlCache.text
}

# Every ticker in the page's CO table, in page order.
function Get-AllTickers {
  $html = Get-PageHtml
  return @([regex]::Matches($html, "(?m)^  ([A-Z0-9]+):\{(?:label:'[^']*',\s*)?name:'[^']+',\s*tv:'") | ForEach-Object { $_.Groups[1].Value })
}

# The 7 layers from the page's LAYERS table: number, name, sub-sectors with tickers.
function Get-Layers {
  $html = Get-PageHtml
  $start = $html.IndexOf('const LAYERS = [')
  $end = $html.IndexOf("`n];", $start)
  $block = $html.Substring($start, $end - $start)
  $heads = [regex]::Matches($block, "\{n:(\d), name:'([^']+)'")
  $out = @()
  for ($i = 0; $i -lt $heads.Count; $i++) {
    $from = $heads[$i].Index
    $to = if ($i + 1 -lt $heads.Count) { $heads[$i + 1].Index } else { $block.Length }
    $chunk = $block.Substring($from, $to - $from)
    $subs = @([regex]::Matches($chunk, "\{s:'([^']+)', s_th:'[^']*', t:\[([^\]]*)\]") | ForEach-Object {
      [pscustomobject]@{ name = $_.Groups[1].Value; tickers = @([regex]::Matches($_.Groups[2].Value, "'([A-Z0-9]+)'") | ForEach-Object { $_.Groups[1].Value }) }
    })
    $out += [pscustomobject]@{ n = [int]$heads[$i].Groups[1].Value; name = $heads[$i].Groups[2].Value; subs = $subs
      tickers = @($subs | ForEach-Object { $_.tickers } | Select-Object -Unique) }
  }
  return $out
}

function Find-Claude {
  if ($env:CLAUDE_EXE -and (Test-Path $env:CLAUDE_EXE)) { return $env:CLAUDE_EXE }
  $cmd = Get-Command claude -ErrorAction SilentlyContinue | Where-Object { $_.CommandType -eq 'Application' } | Select-Object -First 1
  if ($cmd) { return $cmd.Source }
  $cands = @()
  $cands += Get-ChildItem "$env:USERPROFILE\.local\bin\claude.exe" -ErrorAction SilentlyContinue
  $cands += Get-ChildItem "$env:LOCALAPPDATA\Claude-Data\*\claude-code\*\*\claude.exe" -ErrorAction SilentlyContinue
  $cands += Get-ChildItem "$env:APPDATA\Claude\claude-code\*\claude.exe" -ErrorAction SilentlyContinue
  $hit = $cands | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($hit) { return $hit.FullName }
  return $null
}

# Quote one argument for a Windows command line (CommandLineToArgvW rules).
function ConvertTo-CmdArg([string]$a) {
  if ($a -eq '') { return '""' }
  if ($a -notmatch '[\s"]') { return $a }
  $sb = New-Object Text.StringBuilder; [void]$sb.Append('"'); $bs = 0
  foreach ($ch in $a.ToCharArray()) {
    if ($ch -eq '\') { $bs++ }
    elseif ($ch -eq '"') { [void]$sb.Append('\' * ($bs * 2 + 1)); [void]$sb.Append('"'); $bs = 0 }
    else { if ($bs) { [void]$sb.Append('\' * $bs) }; [void]$sb.Append($ch); $bs = 0 }
  }
  [void]$sb.Append('\' * ($bs * 2)); [void]$sb.Append('"')
  return $sb.ToString()
}

# Start `claude` with arguments, send $Stdin as the prompt, return the Process
# (stdout redirected as UTF-8; caller reads it).
function Start-Claude([string[]]$ClaudeArgs, [string]$Stdin) {
  $exe = Find-Claude
  if (-not $exe) { throw 'Claude Code CLI not found. Install it (https://claude.com/claude-code) or set $env:CLAUDE_EXE.' }
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = $exe
  $psi.Arguments = ($ClaudeArgs | ForEach-Object { ConvertTo-CmdArg $_ }) -join ' '
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.StandardOutputEncoding = $Utf8
  $psi.CreateNoWindow = $true
  $psi.WorkingDirectory = $AiRoot
  $p = [Diagnostics.Process]::Start($psi)
  $bytes = $Utf8.GetBytes($Stdin)
  $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
  $p.StandardInput.Close()
  return $p
}

# ------------------------------------------------------------------ AI accounts / providers
# ai-accounts.json holds profiles and which profile+model each task uses. It never holds passwords:
# each CLI signs in through its own browser login and keeps its own token.
$Global:AccountsFile = Join-Path $AiRoot 'ai-accounts.json'
$Global:ProviderModels = @{
  claude = @('claude-opus-5-5', 'claude-sonnet-5-5', 'claude-haiku-5-5', 'claude-fable-5-2')
  codex = @('')          # '' = the CLI's default model; more are read from ~/.codex/models_cache.json when present
  antigravity = @('')    # filled from `agy models`
}
function Get-Accounts {
  if (Test-Path $AccountsFile) { try { return [IO.File]::ReadAllText($AccountsFile, $Utf8) | ConvertFrom-Json } catch {} }
  return ([ordered]@{
    profiles = @(
      [ordered]@{ id = 'claude'; provider = 'claude'; label = 'Claude'; configDir = '' },
      [ordered]@{ id = 'codex'; provider = 'codex'; label = 'Codex (ChatGPT)'; configDir = '' },
      [ordered]@{ id = 'antigravity'; provider = 'antigravity'; label = 'Antigravity (Google)'; configDir = '' })
    tasks = [ordered]@{
      analysis = [ordered]@{ profile = 'claude'; model = 'claude-opus-5-5' }
      news = [ordered]@{ profile = 'claude'; model = 'claude-sonnet-5-5' }
      chat = [ordered]@{ profile = 'claude'; model = 'claude-sonnet-5-5' } }
  } | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
}
# Judging panel for the judged scores (moat, AI opportunity): each model scores independently; the page takes the
# weighted average of the models that have results. Models that are not signed in are skipped when scoring.
$Global:DefaultJudges = @(
  [ordered]@{ profile = 'claude'; model = 'claude-opus-5-5'; effort = 'high'; weight = 1 },   # 'max' costs far more tokens for little change in 0-20 scores
  [ordered]@{ profile = 'antigravity'; model = 'gemini-4-neon-high'; effort = 'high'; weight = 1 },
  [ordered]@{ profile = 'codex'; model = 'gpt-6.2-sol'; effort = 'high'; weight = 1 })
function Get-Judges {
  $acc = Get-Accounts
  $j = if ($acc.PSObject.Properties['judges'] -and $acc.judges) { @($acc.judges) } else { @($DefaultJudges | ForEach-Object { [pscustomobject]$_ }) }
  return @($j | Where-Object { $p = $_.profile; @($acc.profiles | Where-Object { $_.id -eq $p }).Count })
}
# The three company-profile steps (draft, revise, check), from ai-accounts.json "profileSteps" or the defaults.
function Get-ProfileSteps {
  $acc = Get-Accounts
  if ($acc.PSObject.Properties['profileSteps'] -and $acc.profileSteps) { return @($acc.profileSteps) }
  return @($DefaultProfileSteps | ForEach-Object { [pscustomobject]$_ })
}
# Panel members can be switched off (on = false in ai-accounts.json, or the checkboxes on the page): 1, 2 or 3 models run.
# A judge that is off is not asked for new scores; the scores it gave earlier still count in the page's average.
function Test-PanelOn($x) { return -not ($x.PSObject.Properties['on'] -and $x.on -eq $false) }
# Judges that can run right now: switched on, not out of usage, signed in.
function Get-ActiveJudges {
  $acc = Get-Accounts; $lim = Get-AccountLimits
  return @(Get-Judges | Where-Object { (Test-PanelOn $_) -and -not $lim.ContainsKey([string]$_.profile) } | Where-Object { $p = $_.profile; $prof = @($acc.profiles | Where-Object { $_.id -eq $p })[0]; (Get-ProfileStatus $prof).signedIn })
}
# ticker -> sector key (lens) from the CO table.
function Get-LensMap {
  $html = Get-PageHtml; $map = @{}
  foreach ($m in [regex]::Matches($html, "(?m)^  ([A-Z0-9]+):\{[^\n]*?lens:'(\w+)'")) { $map[$m.Groups[1].Value] = $m.Groups[2].Value }
  return $map
}
function Save-Accounts($acc) { [IO.File]::WriteAllText($AccountsFile, ($acc | ConvertTo-Json -Depth 5), $Utf8) }
function Find-AiExe([string]$provider) {
  switch ($provider) {
    'claude' { return Find-Claude }
    'codex' {
      if ($env:CODEX_EXE -and (Test-Path $env:CODEX_EXE)) { return $env:CODEX_EXE }
      $c = Get-Command codex -ErrorAction SilentlyContinue | Where-Object { $_.CommandType -eq 'Application' } | Select-Object -First 1
      if ($c) { return $c.Source }
      $h = Get-ChildItem "$env:USERPROFILE\.vscode\extensions\openai.chatgpt-*\bin\windows-x86_64\codex.exe" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
      if ($h) { return $h.FullName }; return $null }
    'antigravity' { $p = "$env:USERPROFILE\.gemini\bin\agy.exe"; if (Test-Path $p) { return $p }; return $null }
  }
  return $null
}
# Environment for a profile: a separate config folder keeps a separate signed-in account.
function Get-ProfileEnv($prof) {
  $e = @{}
  if ($prof.configDir) {
    if ($prof.provider -eq 'claude') { $e['CLAUDE_CONFIG_DIR'] = $prof.configDir }
    if ($prof.provider -eq 'codex') { $e['CODEX_HOME'] = $prof.configDir }
  }
  return $e
}
function Start-AiProcess([string]$exe, [string[]]$cliArgs, [string]$stdin, $envVars) {
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = $exe
  $psi.Arguments = ($cliArgs | ForEach-Object { ConvertTo-CmdArg $_ }) -join ' '
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.WorkingDirectory = $AiRoot
  $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.StandardOutputEncoding = $Utf8
  $psi.RedirectStandardError = $true; $psi.StandardErrorEncoding = $Utf8
  if ($envVars) { foreach ($k in $envVars.Keys) { $psi.EnvironmentVariables[$k] = $envVars[$k] } }
  $p = [Diagnostics.Process]::Start($psi)
  # Read stderr in the background (avoids a pipe deadlock); Get-AiError reads it after exit.
  $p | Add-Member -NotePropertyName ErrTask -NotePropertyValue $p.StandardError.ReadToEndAsync()
  if ($stdin) { $b = $Utf8.GetBytes($stdin); $p.StandardInput.BaseStream.Write($b, 0, $b.Length) }
  $p.StandardInput.Close()
  return $p
}
function Get-AiError($p) { try { $t = $p.ErrTask.Result.Trim(); if ($t.Length -gt 400) { $t = $t.Substring(0, 400) }; return $t } catch { return '' } }
# Resolve which profile and model a task uses (explicit -Account/-Model win).
function Resolve-AiChoice([string]$Task, [string]$Account, [string]$Model) {
  $acc = Get-Accounts
  $t = $acc.tasks.$Task
  $id = if ($Account) { $Account } elseif ($t) { $t.profile } else { 'claude' }
  $prof = @($acc.profiles | Where-Object { $_.id -eq $id })[0]
  if (-not $prof) { throw "No AI account '$id' in ai-accounts.json" }
  $m = if ($PSBoundParameters.ContainsKey('Model') -and $Model) { $Model } elseif (-not $Account -and $t) { $t.model } elseif ($prof.provider -eq 'claude') { 'claude-sonnet-5-5' } else { '' }
  return [pscustomobject]@{ profile = $prof; model = $m }
}
<#
  Invoke-AI: one call for every provider. Runs the profile's CLI headless with web search,
  optional JSON-schema output, optional session to continue. Returns
  { text, structured, costUsd, sessionId, provider, model, account }.
#>
function Invoke-AI([string]$Task, [string]$Prompt, [string]$SchemaPath, [string]$Account, [string]$Model, [string]$System, [string]$SessionId, [string]$Effort) {
  # An account that runs out of usage is recorded until it resets, so other jobs skip it (see Set-AccountLimit).
  try { return Invoke-AICore @PSBoundParameters }
  catch { $m = $_.Exception.Message; if (Test-LimitError $m) { try { Set-AccountLimit ([string](Resolve-AiChoice $Task $Account $Model).profile.id) $m } catch {} }; throw }
}
function Invoke-AICore([string]$Task, [string]$Prompt, [string]$SchemaPath, [string]$Account, [string]$Model, [string]$System, [string]$SessionId, [string]$Effort) {
  $c = Resolve-AiChoice $Task $Account $Model
  $prof = $c.profile; $m = $c.model; $prov = [string]$prof.provider
  $exe = Find-AiExe $prov
  if (-not $exe) { throw "$prov CLI not found on this computer." }
  $env1 = Get-ProfileEnv $prof
  $out = [pscustomobject]@{ text = ''; structured = $null; costUsd = $null; tokens = $null; sessionId = $null; provider = $prov; model = $m; account = $prof.label }
  # tokens = everything the model read and wrote (cache reads included), when the CLI reports it
  $sumTok = { param($u, [string[]]$f) if (-not $u) { return $null }; $n = 0; foreach ($k in $f) { if ($u.PSObject.Properties[$k] -and $u.$k) { $n += [double]$u.$k } }; if ($n) { [int64]$n } else { $null } }
  # A model name that already ends in an effort level (gemini-4-neon-xhigh) sets the effort itself;
  # adding a different --effort makes the CLI refuse the call.
  if ($m -match '-(low|medium|high|xhigh|max)$') { $Effort = '' }
  switch ($prov) {
    'claude' {
      # --strict-mcp-config (no --mcp-config) loads no MCP servers and --disable-slash-commands no skills, so their
      # tool lists and descriptions are not sent as input on every call (fewer tokens). Not --bare: it skips the keychain sign-in.
      $a = @('-p', '--output-format', 'json', '--tools', 'WebSearch,WebFetch', '--allowedTools', 'WebSearch,WebFetch', '--permission-prompts', 'none',
        '--strict-mcp-config', '--disable-slash-commands')
      if ($m) { $a += @('--model', $m) }
      if ($Effort) { $a += @('--effort', $Effort) }
      if ($SchemaPath) { $a += @('--json-schema', ([IO.File]::ReadAllText($SchemaPath, $Utf8) | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress)) }
      if ($System) { $a += @('--system-prompt', $System) }
      if ($SessionId) { $a += @('--resume', $SessionId) } elseif ($Task -ne 'chat') { $a += '--no-session-persistence' }
      $p = Start-AiProcess $exe $a $Prompt $env1
      $raw = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
      $r = $null; try { $r = $raw | ConvertFrom-Json } catch {}
      if (-not $r) { throw "Claude returned no JSON (exit $($p.ExitCode)): $($raw.Substring(0, [math]::Min(300, $raw.Length))) $(Get-AiError $p)" }
      if ($r.is_error) { throw "Claude error: $($r.result)" }
      $out.text = [string]$r.result; $out.structured = $r.structured_output; $out.costUsd = $r.total_cost_usd; $out.sessionId = $r.session_id
      $out.tokens = & $sumTok $r.usage @('input_tokens', 'cache_creation_input_tokens', 'cache_read_input_tokens', 'output_tokens')
    }
    'codex' {
      $a = @('--search', 'exec')
      if ($SessionId) { $a += @('resume', $SessionId) }
      $a += @('--skip-git-repo-check', '-s', 'read-only', '--json')
      if ($m) { $a += @('-m', $m) }
      if ($Effort) { $a += @('-c', "model_reasoning_effort=$(if ($Effort -in 'xhigh', 'max') { 'high' } else { $Effort })") }
      if ($SchemaPath -and -not $SessionId) { $a += @('--output-schema', $SchemaPath) }
      $a += '-'
      $p = Start-AiProcess $exe $a ($(if ($System) { "$System`n`n" } else { '' }) + $Prompt) $env1
      $raw = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
      foreach ($line in ($raw -split "`n")) {
        if (-not $line.Trim().StartsWith('{')) { continue }
        try { $ev = $line | ConvertFrom-Json } catch { continue }
        if ($ev.type -eq 'thread.started') { $out.sessionId = $ev.thread_id }
        elseif ($ev.type -eq 'item.completed' -and $ev.item.type -eq 'agent_message') { $out.text = [string]$ev.item.text }
        elseif ($ev.type -eq 'turn.completed' -and $ev.usage) { $tk = & $sumTok $ev.usage @('input_tokens', 'output_tokens'); if ($tk) { $out.tokens = [int64]$out.tokens + $tk } }
        elseif ($ev.type -in 'error', 'turn.failed') { throw "Codex error: $(if ($ev.message) { $ev.message } else { $ev.error.message })" }
      }
      if (-not $out.text) { throw "Codex returned no answer (exit $($p.ExitCode)): $(Get-AiError $p)" }
    }
    'antigravity' {
      $a = @('--output-format', 'json', '--mode', 'plan')
      if ($m) { $a += @('--model', $m) }
      if ($Effort) { $a += @('--effort', $Effort) }
      if ($SchemaPath) { $a += @('--json-schema', $SchemaPath) }
      if ($SessionId) { $a += @('--conversation', $SessionId) }
      # Headless agy cannot ask for shell permission: keep it to web search / page reading, and ask for publisher links.
      $rules = 'Tool rules: use only web search and web page reading. Never run shell commands and never read or write local files. For every source give the original publisher URL, not a search redirect link.'
      $a += ('-p=' + $rules + "`n`n" + $(if ($System) { "$System`n`n" } else { '' }) + $Prompt)
      $p = Start-AiProcess $exe $a '' $env1
      $raw = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
      $r = $null; try { $r = $raw | ConvertFrom-Json } catch {}
      if (-not $r) { throw "Antigravity returned no JSON (exit $($p.ExitCode)): $($raw.Substring(0, [math]::Min(300, $raw.Length))) $(Get-AiError $p)" }
      if ($r.status -ne 'SUCCESS') { throw "Antigravity error: $($r.status) $($r.error) $($r.response)" }
      $out.text = [string]$r.response; $out.structured = $r.structured_output; $out.sessionId = $r.conversation_id
    }
    default { throw "Unknown provider $prov" }
  }
  if ($SchemaPath -and -not $out.structured -and $out.text) {
    $s = $out.text.IndexOf('{'); $e = $out.text.LastIndexOf('}')
    if ($s -ge 0 -and $e -gt $s) { try { $out.structured = $out.text.Substring($s, $e - $s + 1) | ConvertFrom-Json } catch {} }
  }
  return $out
}
# Signed-in status of one profile (no secrets read).
function Get-ProfileStatus($prof) {
  $ErrorActionPreference = 'Continue'   # CLIs print progress on stderr
  $exe = Find-AiExe $prof.provider
  $st = [ordered]@{ id = $prof.id; installed = [bool]$exe; signedIn = $false; account = '' }
  if (-not $exe) { return $st }
  $envs = Get-ProfileEnv $prof
  $saved = @{}; foreach ($k in $envs.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $envs[$k]) }
  try {
    switch ($prof.provider) {
      'claude' { $j = & $exe auth status 2>$null | Out-String | ConvertFrom-Json; $st.signedIn = [bool]$j.loggedIn; $st.account = (@($j.email, $j.orgName) | Where-Object { $_ }) -join ' - ' }
      'codex' { $t = ((& $exe login status 2>&1 | ForEach-Object { "$_" }) -join ' ').Trim(); $st.signedIn = $t -match '(?i)logged in' -and $t -notmatch '(?i)not logged in'; $st.account = $t }
      'antigravity' { $t = ((& $exe models 2>&1 | ForEach-Object { "$_" }) -join "`n"); $st.signedIn = $t -match 'gemini'; $st.account = if ($st.signedIn) { 'Google account (signed in to Antigravity)' } else { '' } }
    }
  } catch {} finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) } }
  return $st
}
function Get-ProviderModels([string]$provider) {
  $ErrorActionPreference = 'Continue'
  switch ($provider) {
    'claude' { return $ProviderModels.claude }
    'antigravity' { $exe = Find-AiExe 'antigravity'; if (-not $exe) { return @('') }; return @('') + @((& $exe models 2>$null) | Where-Object { $_ -match '^\S+\t' } | ForEach-Object { ($_ -split "`t")[0] }) }
    'codex' {
      $f = "$env:USERPROFILE\.codex\models_cache.json"; $ms = @('')
      if (Test-Path $f) { try { $j = [IO.File]::ReadAllText($f, $Utf8) | ConvertFrom-Json; $ms += @($j.models | ForEach-Object { if ($_.slug) { $_.slug } elseif ($_.id) { $_.id } }) } catch {} }
      return @($ms | Select-Object -Unique)
    }
  }
  return @('')
}
# Usage-limit / rate-limit messages from any provider: stop instead of retrying.
function Test-LimitError([string]$msg) {
  return $msg -match '(?i)(usage|rate)[ _-]?limit|limit (reached|exceeded|resets)|hit your limit|quota|\b429\b|overloaded|out of (extra )?usage|extra usage|credit balance|too many requests|resource[_ ]exhausted|insufficient_quota'
}

# Sign-in problems (expired or missing login): later jobs on the same account would fail the same way.
function Test-AuthError([string]$msg) {
  return $msg -match '(?i)\b401\b|unauthori[sz]ed|not logged in|missing bearer|please (log|sign) ?in|authentication (failed|required)|invalid api key|token (has )?expired'
}
# ------------------------------------------------------------------ usage limits: carry on with the other accounts
# An account that hits its usage limit is recorded here until it resets ("try again at 12:56 PM"; 1 hour when the
# message gives no time). Every job reads it: analyses and news switch to another signed-in account, the judging
# panel and the profile steps leave that model out, and the rest carry on. Not *.json: the bridge reads .jobs\*.json as job states.
$Global:LimitsFile = Join-Path $AiJobs 'limits.state'
# Short rate limits / overload: fall back for this call, but do not mark the account as out.
function Test-TransientLimit([string]$msg) { return $msg -match '(?i)overloaded|too many requests|\b429\b|rate[ _-]?limit' -and $msg -notmatch '(?i)usage|quota|try again at|resets?\b|out of|credit|insufficient' }
function Get-LimitResetTime([string]$msg) {
  $now = Get-Date
  $m = [regex]::Match($msg, '(?i)(?:again|reset)[^\n]{0,40}?\b(\d{1,2})(?::(\d{2}))?\s*([ap])\.?m\b')
  # A date in the message ("try again at Dec 30th, 2026 2:12 AM") matters for limits that last several days.
  $d = [regex]::Match($msg, '(?i)(?:again|reset)[^\n]{0,20}?\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?\s+(\d{1,2})(?:st|nd|rd|th)?\b(?:,?\s+(\d{4}))?')
  if ($d.Success) {
    try {
      $mon = [array]::IndexOf(@('jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec'), $d.Groups[1].Value.ToLower()) + 1
      $t = New-Object datetime $(if ($d.Groups[3].Success) { [int]$d.Groups[3].Value } else { $now.Year }), $mon, ([int]$d.Groups[2].Value)
      if (-not $d.Groups[3].Success -and $t -lt $now.AddDays(-180)) { $t = $t.AddYears(1) }   # "Jan 2" read in December
      if ($m.Success) { $h = [int]$m.Groups[1].Value % 12; if ($m.Groups[3].Value -match '(?i)p') { $h += 12 }; $t = $t.AddHours($h).AddMinutes([int]('0' + $m.Groups[2].Value)) }
      return $(if ($t -gt $now) { $t } else { $now.AddHours(1) })
    } catch {}
  }
  if ($m.Success) {
    $h = [int]$m.Groups[1].Value % 12; if ($m.Groups[3].Value -match '(?i)p') { $h += 12 }
    $t = $now.Date.AddHours($h).AddMinutes([int]('0' + $m.Groups[2].Value))
    if ($t -le $now) { $t = $t.AddDays(1) }
    return $t
  }
  return $now.AddHours(1)
}
# profile id -> { until (UTC), message } for accounts still out of usage.
function Get-AccountLimits {
  $o = @{}
  if (Test-Path $LimitsFile) {
    try { ([IO.File]::ReadAllText($LimitsFile, $Utf8) | ConvertFrom-Json).PSObject.Properties | ForEach-Object { if (([datetime]$_.Value.until).ToUniversalTime() -gt (Get-Date).ToUniversalTime()) { $o[$_.Name] = $_.Value } } } catch {}
  }
  return $o
}
function Set-AccountLimit([string]$profileId, [string]$msg) {
  if (-not $profileId -or (Test-TransientLimit $msg)) { return }
  $o = Get-AccountLimits
  $o[$profileId] = [ordered]@{ until = (Get-LimitResetTime $msg).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); message = $(if ($msg.Length -gt 200) { $msg.Substring(0, 200) } else { $msg }) }
  if (-not (Test-Path $AiJobs)) { New-Item -ItemType Directory -Force $AiJobs | Out-Null }
  for ($try = 1; $try -le 5; $try++) { try { [IO.File]::WriteAllText($LimitsFile, ($o | ConvertTo-Json -Depth 3 -Compress), $Utf8); break } catch { Start-Sleep -Milliseconds (200 * $try) } }
}
function Test-AccountLimited([string]$profileId) { return (Get-AccountLimits).ContainsKey($profileId) }
# "Codex (ChatGPT) is out of usage until 12:56" for a limited account, else ''.
function Get-LimitNote([string]$profileId) {
  $l = (Get-AccountLimits)[$profileId]; if (-not $l) { return '' }
  $p = @((Get-Accounts).profiles | Where-Object { $_.id -eq $profileId })[0]
  $u = ([datetime]$l.until).ToLocalTime()
  return "$(if ($p) { $p.label } else { $profileId }) is out of usage until $($u.ToString($(if ($u.Date -eq (Get-Date).Date) { 'HH:mm' } else { 'd MMM HH:mm' }), [Globalization.CultureInfo]::InvariantCulture))"
}
# profile id -> reset time (UTC) of the accounts that are out of usage now, for the page.
function Get-LimitUntil { $o = [ordered]@{}; foreach ($e in (Get-AccountLimits).GetEnumerator()) { $o[[string]$e.Key] = ([datetime]$e.Value.until).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }; return $o }

# Models to use on each other account when a task's own account is out (same class of model).
$Global:FallbackModels = @{
  analysis = @{ claude = 'claude-opus-5-5'; codex = 'gpt-6.2-sol'; antigravity = 'gemini-4-neon-high' }
  news = @{ claude = 'claude-sonnet-5-5'; codex = 'gpt-6.2-astra'; antigravity = 'gemini-4-neon-medium' } }
# The task's own account and model first, then every other account with its fallback model.
function Get-AiCandidates([string]$Task, [string]$Account, [string]$Model) {
  $first = Resolve-AiChoice $Task $Account $Model
  $list = @($first)
  $fb = $FallbackModels[$Task]
  if ($fb) {
    foreach ($p in @((Get-Accounts).profiles)) {
      if ($p.id -eq $first.profile.id -or -not $fb.ContainsKey([string]$p.provider)) { continue }
      $list += [pscustomobject]@{ profile = $p; model = $fb[[string]$p.provider] }
    }
  }
  return $list
}
<#
  Invoke-AIFallback: Invoke-AI on the task's account; when that account is out of usage or signed out, the next
  signed-in account takes over (skipping accounts already recorded as out). $OnSwitch { param($choice, $why) } is
  called before a fallback runs. Throws "Every AI account hit a usage limit ..." only when none is left.
#>
function Invoke-AIFallback([string]$Task, [string]$Prompt, [string]$SchemaPath, [string]$Account, [string]$Model, [string]$Effort, [scriptblock]$OnSwitch) {
  $why = @(); $limited = Get-AccountLimits
  foreach ($c in @(Get-AiCandidates $Task $Account $Model)) {
    $id = [string]$c.profile.id
    if ($limited.ContainsKey($id)) { $why += (Get-LimitNote $id); continue }
    if ($why.Count) {   # a fallback: only a signed-in account, and a prompt that fits (Antigravity takes ~32k characters on its command line)
      if ($c.profile.provider -eq 'antigravity' -and $Prompt.Length -gt 28000) { continue }
      if (-not (Get-ProfileStatus $c.profile).signedIn) { continue }
      if ($OnSwitch) { & $OnSwitch $c ($why -join '; ') }
    }
    try { return Invoke-AI -Task $Task -Prompt $Prompt -SchemaPath $SchemaPath -Account $id -Model $c.model -Effort $Effort }
    catch {
      $m = $_.Exception.Message
      if ((Test-LimitError $m) -or (Test-AuthError $m)) { $why += "$($c.profile.label): $m"; continue }
      throw
    }
  }
  throw "Every AI account hit a usage limit or sign-in problem: $($why -join ' | ')"
}

# Provider name of a job key: L1-L7 = news task, J-<sector>-<profile> = that judge, anything else = analysis task.
function Get-JobProvider([string]$key, [string]$Account, [string]$Model) {
  try {
    if ($key -match '^J-[a-z]+-(.+)$') { $id = $Matches[1]; return [string](@((Get-Accounts).profiles | Where-Object { $_.id -eq $id })[0].provider) }
    if ($key -match '^P-') { return '' }   # profiles use three providers in turn; the job skips a step whose account fails
    return [string](Resolve-AiChoice $(if ($key -match '^L[1-7]$') { 'news' } else { 'analysis' }) $Account $Model).profile.provider
  } catch { return '' }
}
$Global:SignInHint = @{ claude = 'Claude'; codex = 'Codex'; antigravity = 'Antigravity' }

function Get-ClaudeAuth {
  $exe = Find-Claude
  if (-not $exe) { return [pscustomobject]@{ found = $false; loggedIn = $false; path = $null } }
  try {
    $j = & $exe auth status 2>$null | Out-String | ConvertFrom-Json
    return [pscustomobject]@{ found = $true; loggedIn = [bool]$j.loggedIn; method = $j.authMethod; path = $exe }
  } catch { return [pscustomobject]@{ found = $true; loggedIn = $false; path = $exe } }
}

# Read one company's basics from the CO table in the HTML.
function Get-Company([string]$Ticker) {
  $html = Get-PageHtml
  $m = [regex]::Match($html, "(?m)^\s*$([regex]::Escape($Ticker)):\{(?:label:'[^']*',\s*)?name:'([^']+)',\s*tv:'([^']+)'")
  if (-not $m.Success) { return $null }
  $chunk = $html.Substring($m.Index, [math]::Min(4000, $html.Length - $m.Index))
  $get = { param($k) $x = [regex]::Match($chunk, "\b$k\s*:\s*'((?:[^'\\]|\\.)*)'"); if ($x.Success) { $x.Groups[1].Value } else { '' } }
  # AI-opportunity sub-scores live in the OPP table: TICKER:[exp,mkt,pos,bot,opt]
  $opp = $null
  $os = $html.IndexOf('const OPP = {')
  if ($os -ge 0) {
    $ob = $html.Substring($os, $html.IndexOf('};', $os) - $os)
    $om = [regex]::Match($ob, "\b$([regex]::Escape($Ticker)):\[(\d+),(\d+),(\d+),(\d+),(\d+)\]")
    if ($om.Success) { $opp = @(1..5 | ForEach-Object { [int]$om.Groups[$_].Value }) }
  }
  # Revenue-mix estimate lives in the MIX table: TICKER:['FY2025', ['label','label_th',pct,tag], ...]
  $mix = ''
  $ms = $html.IndexOf('const MIX = {')
  if ($ms -ge 0) {
    $mb = $html.Substring($ms, $html.IndexOf('};', $ms) - $ms)
    $mm = [regex]::Match($mb, "(?m)^\s*$([regex]::Escape($Ticker)):\['([^']*)'(.*)\],?\s*$")
    if ($mm.Success) {
      $tags = @{ '2' = 'ai'; '1' = 'partly'; '0' = 'none' }
      $parts = [regex]::Matches($mm.Groups[2].Value, "\['((?:[^'\\]|\\.)*)','(?:[^'\\]|\\.)*',(\d+),(\d)\]") | ForEach-Object { "$($_.Groups[1].Value) $($_.Groups[2].Value)% ($($tags[$_.Groups[3].Value]))" }
      $mix = "$($mm.Groups[1].Value): " + $(if ($parts) { $parts -join '; ' } else { 'no revenue yet' })
    }
  }
  [pscustomobject]@{
    ticker = $Ticker; name = $m.Groups[1].Value; tv = $m.Groups[2].Value
    moat = (& $get 'moat'); does = (& $get 'does'); opp = $opp; mix = $mix
  }
}

function Write-JobStatus([string]$Ticker, [string]$State, [string]$Message) {
  if (-not (Test-Path $AiJobs)) { New-Item -ItemType Directory -Force $AiJobs | Out-Null }
  $o = [ordered]@{ ticker = $Ticker; state = $State; message = $Message; pid = $PID; at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
  # Google Drive (or another job) can hold the file for a moment: retry instead of crashing the run.
  $path = Join-Path $AiJobs "$Ticker.json"; $json = $o | ConvertTo-Json -Compress
  for ($i = 1; $i -le 10; $i++) {
    try { [IO.File]::WriteAllText($path, $json, $Utf8); return }
    catch [System.IO.IOException] { if ($i -eq 10) { Write-Warning "Could not write job status $Ticker`: $($_.Exception.Message)"; return }; Start-Sleep -Milliseconds (300 * $i) }
  }
}
