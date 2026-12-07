# [BROWSERS]

Browser pages debug through js-debug `pwa-chrome`, which maps page URLs to local files under `webRoot`.

## [01]-[LAUNCH]

Launch a fresh headless Chrome profile serving an HTTP page:
- Launch `session` with `url` `http://<host>:<port>/<path>`, `cwd` as `webRoot`, breakpoints, and `settings` `{"runtimeArgs": ["--headless=new"]}`
- Serve ES module pages over HTTP in place of `file://` to align URLs with `<cwd>` and resolve source maps
- Omit `--headless=new` when a visible window is needed for manual inspection

## [02]-[ATTACH]

Attach to pages inside a Chrome instance started with `--remote-debugging-port=<port>` and a scratch `--user-data-dir`:
1. List open page targets via `curl -s http://127.0.0.1:<port>/json/list | jq -c '.[] | select(.type == "page") | {title, url}'`
2. Attach `session` with `language` `javascript`, `address` `127.0.0.1:<port>`, and `settings` matching one tab via `urlFilter`:

```json
{"type": "pwa-chrome", "webRoot": "<served root>", "urlFilter": "<page URL pattern>"}
```

Choose between CDP attachment and `@effect/ui-devtools` `/mcp`:
- Attach via `pwa-chrome` CDP when stepping through JavaScript frames, evaluating closures, or capturing heap snapshots
- Query `@effect/ui-devtools` `/mcp` (`http://127.0.0.1:4774/mcp`) to inspect `effect/ui` MVU history or dispatch messages without pausing pages
