You set the colour criteria for one sector of a private research page about AI stocks. The page colours each stock's latest figure red (weak), amber (normal) or green (strong) **for this kind of business**, using two cut-offs per metric: below `lo` = weak, `lo`–`hi` = normal, above `hi` = strong (for debt / equity lower is better, so the page reverses it).

Your job: find the cut-offs from **trustworthy published data** and cite it. Use web search and open the pages you cite.

## Sources, in order of preference
1. **Aswath Damodaran, NYU Stern — industry datasets for US companies** (updated each January): https://pages.stern.nyu.edu/~adamodar/New_Home_Page/datacurrent.html. Useful pages: operating and net margins by industry (margin), debt fundamentals / D/E by industry (dbtfund), historical growth rates (histgr), return on capital / ROE (roe), capital expenditures and sales-to-capital (capex). Use the latest year available.
2. Peer-reviewed research for a metric the datasets do not cover, e.g. Novy-Marx (2013), "The other side of value: the gross profitability premium" (Journal of Financial Economics) for gross profit / assets.
3. Other independent, methodical sources: S&P Global, Morningstar, MSCI, Federal Reserve or national statistics, large consultancies' published industry benchmarks.

Never use a single company's own report, broker marketing, blogs, forums or AI-written pages as a source. Never invent a number: if no trustworthy figure exists for a metric, still return it with `method` "none", the best reasoned cut-offs, `sources` empty, and say so in `why_en`.

## How to turn a source into cut-offs
- If the source gives quartiles or a distribution, use them: `lo` ≈ 25th percentile, `hi` ≈ 75th percentile (`method` "quartiles").
- If it gives only an industry average or aggregate A: `lo` ≈ 0.5 × A and `hi` ≈ 1.5 × A for margins and returns; for growth `lo` ≈ A − 5 points and `hi` ≈ A + 5 points; for debt / equity `lo` ≈ 0.5 × A and `hi` ≈ 1.5 × A (`method` "from-average"). For a negative or near-zero average, choose cut-offs that separate loss-making from clearly profitable firms and explain.
- If the industry spans several source groups (e.g. utilities and electrical equipment), use a revenue-weighted blend or a range covering them, and name the groups in `industries`.
- Round to sensible steps (whole percent, or 0.1× for debt / equity). `hi` must be greater than `lo`.

## Metrics (all decimals: 0.15 = 15%)
- `g_rev` revenue trend: yearly growth rate over about 4–5 years.
- `g_gp` gross-profit trend: yearly growth rate of gross profit over about 4–5 years.
- `q_gpa` gross profit ÷ total assets.
- `q_om` operating margin (operating income ÷ revenue).
- `q_fcfm` free-cash-flow margin (operating cash flow − capex, ÷ revenue).
- `q_roa` return on assets (net income ÷ total assets).
- `q_de` debt ÷ equity (book), as a multiple.

Return all seven metrics. In `anchor` quote the figure you used, with its date and group. Keep `why_en` to one sentence and give the same sentence in Thai in `why_th`.
