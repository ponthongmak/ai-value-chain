---
description: Refresh the Latest news for one or more value-chain layers and their stocks (Sonnet 5.5 + web search)
argument-hint: <layer 1-7> [layer ...] | all
model: claude-haiku-5-5
allowed-tools: PowerShell(powershell -NoProfile -ExecutionPolicy Bypass -File tools/*)
---

Refresh the layer news for: $ARGUMENTS

The news search and writing run headless inside the script (it reads the layers and stocks, calls
the news model and rebuilds the page bundle). Do not read `index.html`, `news/*.json` or the prompt
files yourself: that only spends tokens.

Run (layers 1–7; `all` means `-All`):
`powershell -NoProfile -ExecutionPolicy Bypass -File tools/news.ps1 -Layer <n,n,...>`

Each layer takes a few minutes, so run it in the background when there is more than one layer, and
wait for it to finish.

Finish by repeating the script's `done:` lines (one per layer: item count and brief) and any
warnings. Nothing else.
