<#
  fundamentals.ps1 — download financial history from Yahoo Finance for the scores, trend
  charts and peer comparison. Uses no AI.

  Per stock: 4 fiscal years + trailing 12 months (TTM) of the main statement items, the last
  5 quarters of revenue and net income, a rebuilt market cap per year, and the Financing tab's
  extras: key facts (dividend yield, EPS), ownership, earnings (reported vs estimate, next
  report), dividend history and current assets / liabilities (for the current ratio). ALL MONEY IS IN USD, converted at today's exchange rate (the same rate for every
  year, so currency moves do not distort the trends). EPS comes in the currency Yahoo reports it
  in (per ADR for ADRs), dividends in the price currency; both are converted to USD too.

  Yahoo renames statement fields now and then (TotalRevenue, EBITDA and DilutedAverageShares
  stopped returning data in late 2026), so each item lists several field names and the first
  one with data wins. If Yahoo returns no history for a stock, the history saved earlier is kept
  and the stock is marked "stale" instead of being wiped.

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\fundamentals.ps1 -All
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\fundamentals.ps1 -Ticker NVDA,ANT
    add -Quiet to print only the summary (no line per stock)
  Writes data\fundamentals.json (merged) and rebuilds fundamentals.js.
#>
param([string[]]$Ticker, [switch]$All, [switch]$Quiet)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
. (Join-Path $PSScriptRoot 'common.ps1')

$full = $All -or -not $Ticker
if ($full) { $Ticker = Get-AllTickers }
$Ticker = @($Ticker | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ } | ForEach-Object { $_.ToUpper() })
Write-JobStatus 'FUND' 'running' "Downloading figures for $($Ticker.Count) stocks"

$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130 Safari/537.36'
$s = New-Object Microsoft.PowerShell.Commands.WebRequestSession
try { Invoke-WebRequest 'https://fc.yahoo.com' -WebSession $s -UserAgent $ua -UseBasicParsing -TimeoutSec 20 | Out-Null } catch {}
$crumb = (Invoke-WebRequest 'https://query1.finance.yahoo.com/v1/test/getcrumb' -WebSession $s -UserAgent $ua -UseBasicParsing -TimeoutSec 20).Content
if (-not $crumb -or $crumb.Length -gt 40) { Write-JobStatus 'FUND' 'error' 'Could not get a Yahoo session'; throw 'Could not get a Yahoo session (crumb).' }
$cq = [uri]::EscapeDataString($crumb)

function Get-Json([string]$url) { (Invoke-WebRequest $url -WebSession $s -UserAgent $ua -UseBasicParsing -TimeoutSec 30).Content | ConvertFrom-Json }
function Raw($o) { if ($null -ne $o -and $o.PSObject.Properties['raw']) { return [double]$o.raw }; return $null }
function RawDate($o) { $v = Raw $o; if ($null -eq $v -or $v -le 0) { return $null }; return [DateTimeOffset]::FromUnixTimeSeconds([long]$v).UtcDateTime.ToString('yyyy-MM-dd') }
function Rnd($v, [int]$d = 4) { if ($null -eq $v) { return $null }; return [math]::Round([double]$v, $d) }
function Mul($v, $k) { if ($null -eq $v -or $null -eq $k) { return $null }; return [double]$v * $k }
$fx = @{ USD = 1.0 }
function Get-Usd([string]$cur) {   # today's rate: 1 unit of $cur in USD
  if (-not $cur) { return $null }
  if (-not $fx.ContainsKey($cur)) {
    try { $fx[$cur] = [double](Get-Json "https://query1.finance.yahoo.com/v8/finance/chart/$($cur)USD=X?range=5d&interval=1d").chart.result[0].meta.regularMarketPrice }
    catch { $fx[$cur] = $null }
  }
  return $fx[$cur]
}
# Each item: Yahoo field names to try, in order; the first with data wins.
$items = [ordered]@{
  rev = @('OperatingRevenue', 'TotalRevenue'); gp = @('GrossProfit'); oi = @('OperatingIncome'); ni = @('NetIncome'); fcf = @('FreeCashFlow')
  ebitda = @('NormalizedEBITDA', 'EBITDA'); assets = @('TotalAssets'); equity = @('StockholdersEquity'); debt = @('TotalDebt')
  cash = @('CashAndCashEquivalents'); shares = @('DilutedAverageShares', 'OrdinarySharesNumber', 'ShareIssued')
  ca = @('CurrentAssets'); cl = @('CurrentLiabilities') }
$flowKeys = 'rev', 'gp', 'oi', 'ni', 'fcf', 'ebitda'   # TTM comes from trailing*; balance items and share counts from the latest quarter
$names = @(@($items.Values | ForEach-Object { $_ }) + @('EBIT', 'DepreciationAndAmortization') | Select-Object -Unique)
$types = @(foreach ($v in $names) { "annual$v"; "quarterly$v"; "trailing$v" })
$p1 = [DateTimeOffset]::new([datetime]'2018-01-01').ToUnixTimeSeconds(); $p2 = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

# One item's points for one period kind (annual / quarterly / trailing), from the first field name with data.
function Get-Points([hashtable]$raw, [string]$k, [string]$p) {
  foreach ($n in $items[$k]) { $key = "$p$n"; if ($raw.ContainsKey($key) -and $raw[$key].Count) { return $raw[$key] } }
  if ($k -eq 'ebitda' -and $raw.ContainsKey("${p}EBIT") -and $raw.ContainsKey("${p}DepreciationAndAmortization")) {
    # last resort: EBIT + depreciation & amortization on matching dates
    $da = $raw["${p}DepreciationAndAmortization"]
    return @(foreach ($e in $raw["${p}EBIT"]) { $h = @($da | Where-Object { $_.d -eq $e.d }); if ($h.Count) { [pscustomobject]@{ d = $e.d; v = $e.v + $h[0].v } } })
  }
  return @()
}
function Get-Val($pts, [string]$d) { $hit = @($pts | Where-Object { $_.d -eq $d }); if ($hit.Count) { return $hit[0].v }; return $null }
function Get-Last($pts) { $a = @($pts | Where-Object { $_ } | Sort-Object d); if ($a.Count) { return $a[-1] }; return $null }

$file = Join-Path $DataDir 'fundamentals.json'
if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Force $DataDir | Out-Null }
$db = [ordered]@{ fetchedAt = $null; source = 'Yahoo Finance'; currency = 'USD'; stocks = [ordered]@{} }
if (Test-Path $file) { try { ([IO.File]::ReadAllText($file, $Utf8) | ConvertFrom-Json).stocks.PSObject.Properties | ForEach-Object { $db.stocks[$_.Name] = $_.Value } } catch {} }
# Drop stocks no longer on the page. get_Keys(), not .Keys: the ticker KEYS would shadow the .Keys property.
if ($full) { foreach ($old in @($db.stocks.get_Keys())) { if ($Ticker -notcontains $old) { $db.stocks.Remove($old) } } }

$i = 0; $ok = 0; $noHist = @(); $failed = @()
$today = (Get-Date).ToString('yyyy-MM-dd')
foreach ($t in $Ticker) {
  $i++
  $co = Get-Company $t
  if (-not $co) { Write-Warning "[$t] not in the CO table"; $failed += $t; continue }
  $y = ConvertTo-YahooSymbol $co.tv; $ye = [uri]::EscapeDataString($y)
  if (-not $Quiet) { Write-Host "[$i/$($Ticker.Count)] $t ($y)" }
  try {
    $r = (Get-Json "https://query2.finance.yahoo.com/v10/finance/quoteSummary/$ye`?modules=financialData,defaultKeyStatistics,summaryDetail,earningsTrend,price,earningsHistory,earnings,calendarEvents,majorHoldersBreakdown,institutionOwnership&crumb=$cq").quoteSummary.result[0]
    if (-not $r) { throw 'no quoteSummary result' }
    $cur = [string]$r.price.currency; $fin = [string]$r.financialData.financialCurrency; if (-not $fin) { $fin = $cur }
    $kPx = Get-Usd $cur; $kFin = Get-Usd $fin
    if ($null -eq $kPx -or $null -eq $kFin) { throw "no USD rate for $cur/$fin" }
    $mcap = Mul (Raw $r.price.marketCap) $kPx

    # Statement history (fiscal years, TTM, quarters), converted to USD at today's rate.
    $ts = (Get-Json "https://query2.finance.yahoo.com/ws/fundamentals-timeseries/v1/finance/timeseries/$ye`?type=$($types -join ',')&period1=$p1&period2=$p2&crumb=$cq").timeseries.result
    $raw = @{}
    foreach ($res in $ts) { $ty = $res.meta.type[0]; $raw[$ty] = @($res.$ty | Where-Object { $_ -and $_.reportedValue } | ForEach-Object { [pscustomobject]@{ d = [string]$_.asOfDate; v = [double]$_.reportedValue.raw } }) }
    $P = @{}; foreach ($k in $items.Keys) { foreach ($pk in 'annual', 'quarterly', 'trailing') { $P["$pk.$k"] = @(Get-Points $raw $k $pk) } }
    # Fiscal years from revenue; companies without revenue fall back to net income or assets dates.
    $ysrc = $P['annual.rev']; if (-not $ysrc.Count) { $ysrc = $P['annual.ni'] }; if (-not $ysrc.Count) { $ysrc = $P['annual.assets'] }
    $years = @($ysrc | ForEach-Object { $_.d } | Sort-Object -Unique | Select-Object -Last 4)
    $ser = [ordered]@{ t = @() }; foreach ($k in $items.Keys) { $ser[$k] = @() }
    foreach ($d in $years) {
      $ser.t += $d
      foreach ($k in $items.Keys) { $v = Get-Val $P["annual.$k"] $d; $ser[$k] += $(if ($k -eq 'shares') { $v } else { Mul $v $kFin }) }
    }
    $ttmRef = Get-Last $P['trailing.rev']; if (-not $ttmRef) { $ttmRef = Get-Last $P['trailing.ni'] }
    if ($ttmRef -and (-not $years.Count -or $ttmRef.d -gt $years[-1])) {
      $ser.t += 'TTM'
      foreach ($k in $items.Keys) {
        $src = if ($flowKeys -contains $k) { Get-Last $P["trailing.$k"] } else { Get-Last $P["quarterly.$k"] }
        $v = if ($src) { $src.v } else { $null }
        $ser[$k] += $(if ($k -eq 'shares') { $v } else { Mul $v $kFin })
      }
    }
    $qd = @($P['quarterly.rev'] | ForEach-Object { $_.d } | Sort-Object -Unique | Select-Object -Last 5)
    $q = [ordered]@{ t = $qd; rev = @($qd | ForEach-Object { Mul (Get-Val $P['quarterly.rev'] $_) $kFin }); ni = @($qd | ForEach-Object { Mul (Get-Val $P['quarterly.ni'] $_) $kFin }) }

    # Market cap per year = today's market cap × (price then ÷ price now) × (shares then ÷ shares now).
    $mon = (Get-Json "https://query1.finance.yahoo.com/v8/finance/chart/$ye`?range=5y&interval=1mo&events=div").chart.result[0]
    $mt = @($mon.timestamp); $mc = @($mon.indicators.quote[0].close)
    $pxNow = [double]$mon.meta.regularMarketPrice
    $shNow = @($ser.shares | Where-Object { $_ }) | Select-Object -Last 1
    $ser.mcap = @(for ($j = 0; $j -lt $ser.t.Count; $j++) {
      if ($ser.t[$j] -eq 'TTM') { $mcap; continue }
      $end = [DateTimeOffset]::new([datetime]$ser.t[$j]).AddDays(5).ToUnixTimeSeconds(); $p = $null
      for ($m = 0; $m -lt $mt.Count; $m++) { if ($mt[$m] -le $end -and $null -ne $mc[$m]) { $p = [double]$mc[$m] } }
      $sh = $ser.shares[$j]
      if ($p -and $pxNow -and $mcap -and $sh -and $shNow) { $mcap * ($p / $pxNow) * ($sh / $shNow) } else { $null }
    })
    # Dividends paid in the last 5 years (price currency → USD), oldest first.
    # A foreach statement, not ForEach-Object: piped arrays serialize as {value, Count} in Windows PowerShell.
    $divs = New-Object System.Collections.ArrayList
    if ($mon.PSObject.Properties['events'] -and $mon.events -and $mon.events.PSObject.Properties['dividends']) {
      foreach ($dv in @($mon.events.dividends.PSObject.Properties | ForEach-Object { $_.Value } | Sort-Object { [long]$_.date })) {
        [void]$divs.Add(@([DateTimeOffset]::FromUnixTimeSeconds([long]$dv.date).UtcDateTime.ToString('yyyy-MM-dd'), (Rnd (Mul $dv.amount $kPx) 4)))
      }
    }

    # Financing tab: key facts, ownership, earnings. EPS is in the currency Yahoo reports it in (per ADR for ADRs).
    $sd = $r.summaryDetail; $ks = $r.defaultKeyStatistics; $mh = $r.majorHoldersBreakdown
    $epsCur = $cur; $eh = @($r.earningsHistory.history | Where-Object { $_ }); if ($eh.Count -and $eh[0].currency) { $epsCur = [string]$eh[0].currency }
    $kEps = Get-Usd $epsCur; if ($null -eq $kEps) { $kEps = $kPx }
    $keyFacts = [ordered]@{
      dividendYield = Raw $sd.dividendYield; dividendRate = Rnd (Mul (Raw $sd.dividendRate) $kPx); payoutRatio = Raw $sd.payoutRatio
      exDividendDate = RawDate $sd.exDividendDate; eps = Rnd (Mul (Raw $ks.trailingEps) $kPx)
    }
    $top = @($r.institutionOwnership.ownershipList | Where-Object { $_ } | Select-Object -First 5 | ForEach-Object {
      [ordered]@{ name = [string]$_.organization; pct = Raw $_.pctHeld; chg = Raw $_.pctChange; date = RawDate $_.reportDate } })
    $own = [ordered]@{
      shares = Raw $ks.sharesOutstanding; float = Raw $ks.floatShares
      insiders = $(if ($mh) { Raw $mh.insidersPercentHeld } else { Raw $ks.heldPercentInsiders })
      institutions = $(if ($mh) { Raw $mh.institutionsPercentHeld } else { Raw $ks.heldPercentInstitutions })
      instCount = $(if ($mh) { Raw $mh.institutionsCount } else { $null }); top = $top
    }
    $ec = $r.earnings.earningsChart; $fq = @($r.earnings.financialsChart.quarterly | Where-Object { $_ })
    $eq = @($ec.quarterly | Where-Object { $_ } | ForEach-Object {
      $d = [string]$_.date; $f = @($fq | Where-Object { $_.date -eq $d })
      [ordered]@{ q = [string]$_.fiscalQuarter; cq = $d; end = RawDate $_.periodEndDate; reported = RawDate $_.reportedDate
        eps = Rnd (Mul (Raw $_.actual) $kEps); est = Rnd (Mul (Raw $_.estimate) $kEps)
        rev = $(if ($f.Count) { Mul (Raw $f[0].revenue) $kFin } else { $null }) } })
    $ce = $r.calendarEvents.earnings; $ed = @($ce.earningsDate | Where-Object { $_ })
    $next = [ordered]@{
      date = $(if ($ed.Count) { RawDate $ed[0] } else { $null }); estimated = [bool]$ce.isEarningsDateEstimate
      q = [string]$ec.currentFiscalQuarter; end = RawDate $ec.currentPeriodEndDate
      eps = Rnd (Mul (Raw $ce.earningsAverage) $kEps); epsLow = Rnd (Mul (Raw $ce.earningsLow) $kEps); epsHigh = Rnd (Mul (Raw $ce.earningsHigh) $kEps)
      rev = Mul (Raw $ce.revenueAverage) $kFin
    }
    $fy = @(foreach ($tr in @($r.earningsTrend.trend)) { if ($tr.period -eq '0y' -or $tr.period -eq '+1y') {
      [ordered]@{ period = [string]$tr.period; end = [string]$tr.endDate; eps = Rnd (Mul (Raw $tr.earningsEstimate.avg) $kEps); rev = Mul (Raw $tr.revenueEstimate.avg) $kFin
        epsGrowth = Raw $tr.earningsEstimate.growth; revGrowth = Raw $tr.revenueEstimate.growth } } })
    $earn = [ordered]@{ q = $eq; next = $next; fy = $fy }

    $nextY = $null; foreach ($tr in @($r.earningsTrend.trend)) { if ($tr.period -eq '+1y') { $nextY = Raw $tr.revenueEstimate.growth } }
    $entry = [ordered]@{
      symbol = $y; asOf = $today; histAsOf = $today; priceCurrency = $cur; statementCurrency = $fin; epsCurrency = $epsCur
      usdRate = [ordered]@{ price = $kPx; statements = $kFin }
      price = Mul (Raw $r.financialData.currentPrice) $kPx; marketCap = $mcap
      forwardPE = Raw $r.summaryDetail.forwardPE; trailingPE = Raw $r.summaryDetail.trailingPE; revGrowthNextY = $nextY; roe = Raw $r.financialData.returnOnEquity
      keyFacts = $keyFacts; own = $own; earn = $earn; div = $divs
      ser = $ser; q = $q
    }
    if ($ser.t.Count) { $ok++ }
    else {
      # No statement history this time: keep what we had rather than wiping the scores.
      $noHist += $t
      $old = if ($db.stocks.Contains($t)) { $db.stocks[$t] } else { $null }
      if ($old -and $old.ser -and @($old.ser.t).Count) {
        $entry.ser = $old.ser; $entry.q = $old.q
        $entry.histAsOf = if ($old.PSObject.Properties['histAsOf'] -and $old.histAsOf) { $old.histAsOf } else { $old.asOf }
        $entry.stale = "Yahoo returned no statement history on $today; showing history from $($entry.histAsOf)"
      } else { $entry.histAsOf = $null }
      Write-Warning "[$t] no statement history from Yahoo$(if ($entry.Contains('stale')) { ' (kept the saved history)' })"
    }
    $db.stocks[$t] = $entry
  } catch {
    $failed += $t
    Write-Warning "[$t] $($_.Exception.Message)"
    if (-not $db.stocks.Contains($t)) { $db.stocks[$t] = [ordered]@{ symbol = $y; error = $_.Exception.Message } }
  }
  Start-Sleep -Milliseconds 250
}
$db.fetchedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$db.rates = $fx
[IO.File]::WriteAllText($file, ($db | ConvertTo-Json -Depth 8 -Compress), $Utf8)
if ($Quiet) { & (Join-Path $PSScriptRoot 'build-analysis.ps1') | Out-Null } else { & (Join-Path $PSScriptRoot 'build-analysis.ps1') }
$msg = "Figures updated for $ok of $($Ticker.Count) stocks"
if ($noHist.Count) { $msg += "; no statement history: $($noHist -join ', ')" }
if ($failed.Count) { $msg += "; failed: $($failed -join ', ')" }
# Mostly missing history means Yahoo changed something: show it as an error on the page, not "done".
Write-JobStatus 'FUND' $(if ($ok -ge [math]::Ceiling($Ticker.Count / 2)) { 'done' } else { 'error' }) $msg
Write-Host "fundamentals: $msg (USD)"
