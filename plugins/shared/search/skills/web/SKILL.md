---
name: web
description: "Use when a task needs facts, pages, or whole documentation sections from the open web, covering search rounds, page reads, filters, PDFs, and long research"
argument-hint: "[question or URL]"
---

# [SEARCH_WEB]

Open every question with one round of `scripts/search.sh`, read pages it saved, and take a later section for what the round left open. Commands run from this skill's folder, and `<dir>` is a folder git ignores.

[SCRIPTS]:
- [01]-[SEARCH](scripts/search.sh): Cited answer and ranked pages for a question, or every page of a site section
- [02]-[ROWS](scripts/rows.sh): Table of every member of a set a question names, each cell cited

Rules for every step:
- Order: a question about every member of a set, or fields across many rows, starts `scripts/rows.sh` in the background before its round
- Evidence: answers and reports are generated text, so a claim rests on a passage read in the page it cites
- Owner: a fact comes from the page of whoever decides it (vendor, standard, registry, court), and other pages lead there
- Stdin: `xh` takes `-I` on every call, as it sends piped or redirected stdin as a body and turns a GET into a POST
- Use `search:code` for packages, SDK declarations, repositories, and releases
- Use `tool:google` for pages behind a sign-in

Vendor documentation servers answer first for their own products: `claudeCodeDocs`, `openaiDeveloperDocs`, `googleDeveloperDocs`, and `geminiApiDocs`. For Claude Code setup, configuration, or troubleshooting, read the `claudeCodeDocs` workflow resource named `claude` and fetch the page it names.

## [01]-[ROUND]

1. Ask one question with its angles:

```bash
scripts/search.sh '<question>' '<angle>' '<angle>' '<domain>'
```

- Question: one sentence naming product, version, period, and each fact wanted, as both engines rank by meaning and the answer covers what it names
- Angles: up to 10 arguments holding spaces, each a search direction of its own, as a rewording returns the same pages
- Domains: arguments without spaces (`<host>`, `<host>/<path>`, `*.<host>`) that restrict every query, passed when other sources are unusable

| [INDEX] | [NEED]                     | [QUESTION]                                                 | [ANGLE]                            |
| :-----: | :------------------------- | :--------------------------------------------------------- | :--------------------------------- |
|  [01]   | Error or symptom           | Cause and fix of the behavior in `<tool>`                  | Message copied whole               |
|  [02]   | Rule, filing, or statistic | Opens `Prefer a specific primary or official answer page.` | Name of the issuing body's dataset |
|  [03]   | Choice between tools       | Capability, ecosystem, and constraint in place of names    | Independent benchmark              |
|  [04]   | Recent change              | Month and year in the sentence                             | Changelog or announcement          |
|  [05]   | Claim to check             | Claim restated as a question                               | Opposite claim                     |

2. Read the digest, its parts in order:
    - `# Answer`: cited text, `[n]` naming the page file whose name opens with that number
    - `# Pages in <folder>`: one line per page holding file, engines, date, title, and address, cited pages first
    - `exa+tavily`: page both engines found
    - Passages: text under each of the first 12 pages, later pages being leads to open by file
    - `<engine>: <message>`: request that failed, pages of the other engine standing
3. Open the evidence, every page saved whole as Markdown in the folder:

```bash
rg -n -i -C3 -e '<term>' -e '<term>' '<folder>'
```

4. Ask again for each part that no owner's passage covers, separate parts as parallel calls, in names and versions the pages taught
5. Answer once every part has its passage, and name each part where a narrower question found none

## [02]-[SECTIONS]

Documentation sections, guides, and blogs read whole from their root address, each page a file:

```bash
scripts/search.sh 'https://<host>/<section>'
```

- Limit: 100 pages per engine, so a larger site reads one section per call, as parallel calls
- Alias: pages titled `Redirecting…` mark an alias path, and the address a browser ends on returns their text

Sites publish their own page list, which names pages a section read missed:

```bash
xh -I -b GET '<docs-root>/llms.txt' | rg -- '<section>'
xh -I -b GET '<docs-root>/sitemap.xml' | rg -o '<loc>([^<]+)' -r '$1' | rg -- '<section>'
tvly map '<root>' --limit 200 --no-external --json | jq -r '.results[]'
```

Passages on one topic across a site whose pages are unknown, `--instructions` choosing pages and chunks:

```bash
tvly crawl '<root>' --instructions '<question>' --chunks-per-source 3 --max-depth 2 --limit 50 --no-external --json \
    | jq -r '.results[] | "# \(.url)\n\n\(.raw_content)\n"'
```

## [03]-[PAGES]

Known addresses take the first reader that returns the body, as an empty body or a challenge page means refusal:

```bash
# Page as Markdown with title, source, and date in frontmatter
defuddle parse '<url>' -m -f

# Page that refuses scripts, read under a browser's TLS fingerprint
"${ compgen -c curl_chrome | sort -V | tail -n1;}" -sSL --compressed '<url>' | defuddle parse - -m -f

# Pages rendered by JavaScript or changed today, fetched live
xh -I -b --timeout=120 POST https://api.exa.ai/contents "x-api-key:$EXA_API_KEY" urls:='["<url>", "<url>"]' text:=true maxAgeHours:=0 \
    | jq -r '(.results[] | "# \(.url)\n\n\(.text)\n"), (.statuses[] | select(.status == "error") | "\(.id): \(.error.tag)")'

# Page gone from its address, from a web archive
trafilatura -u '<url>' --archived --markdown

# Passages answering one question from up to 20 pages
tvly extract '<url>' '<url>' --query '<question>' --chunks-per-source 5 --extract-depth advanced --json \
    | jq -r '(.results[] | "# \(.url)\n\n\(.raw_content)\n"), (.failed_results[] | "\(.url): \(.error)")'
```

- Documentation hosts serve many pages as Markdown at `<url>.md`, which keeps code blocks and tables a converter can drop
- Tavily text drops code fences, so code and tables come from a saved Exa page, `defuddle`, or the Markdown address
- Extraction errors (`failed_results`, `statuses`) record a failed fetch, and the page can still exist

## [04]-[FILTERS]

One engine's filter serves a need that ranking by meaning misses:

```bash
# Literal phrase: error text, identifier, or quotation
tvly search '"<phrase>" <topic>' --exact-match --json | jq -r '.results[] | "# \(.url)\n\n\(.content)\n"'

# News inside a window, undated pages dropped
tvly search '<topic>' --topic news --start-date '<YYYY-MM-DD>' --end-date '<YYYY-MM-DD>' --filter-by-published-date --json \
    | jq -r '.results[] | "# \(.title) \(.published_date)\n<\(.url)>\n\n\(.content)\n"'

# Prices, availability, and status, from pages fetched within the hour
tvly search '<question>' --max-age-hours 1 --json | jq -r '.results[] | "# \(.url)\n\n\(.content)\n"'

# Publications by meaning inside a window
xh -I -b POST https://api.exa.ai/search "x-api-key:$EXA_API_KEY" query='<description of the publication>' \
    startPublishedDate='<YYYY-MM-DD>' endPublishedDate='<YYYY-MM-DD>' contents:='{"highlights": true}' \
    | jq -r '.results[] | "# \(.title) \(.publishedDate)\n<\(.url)>\n\n\(.highlights | join("\n"))\n"'

# Rows with typed fields, each field cited in grounding
xh -I -b --timeout=120 POST https://api.exa.ai/search "x-api-key:$EXA_API_KEY" query='<rows wanted and their criteria>' type=deep \
    outputSchema:='{"type": "object", "required": ["rows"], "properties": {"rows": {"type": "array", "maxItems": 10,
        "items": {"type": "object", "required": ["name"], "properties": {"name": {"type": "string"}, "<field>": {"type": "string"}}}}}}' \
    | jq '.output | {rows: .content.rows, sources: [.grounding[] | {field, url: .citations[].url}]}'
```

Object schemas hold at most 10 properties over 2 levels, and a wider table goes to a long run.

## [05]-[PDFS]

Rounds and section reads save PDF text, and page layout, tables, and figures come from the file. Page numbers here count from the file's first page, apart from printed labels:

```bash
curl -fsSL --create-dirs -o '<dir>/<name>.pdf' '<pdf-url>'

# Pages holding a literal
mutool draw -q -F stext.json -o - '<dir>/<name>.pdf' \
    | jq -r --arg lit '<literal>' '.pages | to_entries[] | select([.value.blocks[] | .lines[]?.text] | join("\n") | contains($lit)) | .key + 1'

# Table rows of one page as tab-separated cells
mutool draw -q -F stext.json -O segment,table-hunt -o - '<dir>/<name>.pdf' <page> \
    | jq -r '.. | objects | select(.std? == "TR") | [.contents[] | [.. | .text? // empty] | join(" ")] | @tsv'

# Outline entries with page numbers
mutool show '<dir>/<name>.pdf' outline | rg -- '<heading>'
```

Pages whose figures, scans, or merged cells decide a claim are read as images, `Read` taking `file_path` and up to 20 `pages` per call.

## [06]-[LONG_RUNS]

Runs of a minute or more start first as background commands, rounds continue beside them, and their file is read once the command ends:
- Every member of a set, or fields to fill per row -> rows, which finds members a round misses and cites each cell
- Report weighing many sources on a broad question -> Tavily research
- One question -> round, which answers sooner from the same sources

```bash
# Table with a row per member, `-` marking a field no page states
scripts/rows.sh '<rows wanted, criteria each meets, and page that proves one>' '<field>: <meaning and format>' '<field>' > '<dir>/<name>.md'

# Known rows to fill, rows to leave out, and an earlier run continued with its findings
scripts/rows.sh '<rows wanted>' '<field>' '+<known row>' '-<row to leave out>' '<run id>' > '<dir>/<name>.md'

# Cited report
tvly research run '<question, known facts, source limits, and period>' --model pro --timeout 900 --json > '<dir>/<name>.json'
jq -r '.content, (.sources[] | "\(.title) <\(.url)>")' '<dir>/<name>.json'
```

- Query: names what a row is, every criterion, and whose page proves one (owner, registry), as a run plans its searches from that text alone
- Fields: each is a column a run fills from a page or leaves empty, so a claim to check per row goes in as a field of its own
- Heading: `# Rows of <run id>, <stop reason>` holds `schema_satisfied` for a finished table, any other reason marking a partial one its id continues
- Sources: `[n]` after a cell names the page stating it under `# Sources`, where that cell is checked
