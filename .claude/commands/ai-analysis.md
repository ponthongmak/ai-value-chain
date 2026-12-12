---
description: Write or refresh the AI Analysis tab for one or more stocks (Opus 5.5 evaluation + technicals)
argument-hint: <TICKER> [TICKER ...] | all
model: claude-haiku-5-5
allowed-tools: PowerShell(powershell -NoProfile -ExecutionPolicy Bypass -File tools/*)
---

Refresh the AI Analysis for: $ARGUMENTS

The research and writing run headless inside the script (it reads the company data, downloads the
technicals, calls the analysis model and rebuilds the page bundle). Do not read `index.html`,
`analysis/*.json` or the prompt files yourself: that only spends tokens.

- Tickers given: run
  `powershell -NoProfile -ExecutionPolicy Bypass -File tools/analyze.ps1 -Ticker <TICKER,TICKER,...>`
- `all`: run
  `powershell -NoProfile -ExecutionPolicy Bypass -File tools/update.ps1 -Scope all -Parts analysis`
  (skips analyses newer than 7 days; add `-Force` only if the user asked to redo everything).

Each analysis takes 2–5 minutes, so run the command in the background when there is more than one
ticker, and wait for it to finish.

Finish by repeating the script's `done:` lines (one per ticker: stance, thesis, headline) and any
warnings. Nothing else.
