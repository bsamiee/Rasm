# [BROWSERS]

Pages debug through js-debug `pwa-chrome`, which maps URLs to files under `webRoot`.

## [01]-[LAUNCH]

`session` `launch` with `url` starts Chrome on a fresh profile:
- `cwd` is the served root, and `settings` `{"runtimeArgs": ["--headless=new"]}` hides the window
- Pages with ES modules load over HTTP, as `file://` URLs match neither `<cwd>` nor their source maps

## [02]-[ATTACH]

Chrome started with `--remote-debugging-port=<port>` and a scratch `--user-data-dir` takes an attach to one page:
1. List pages with `curl -s http://127.0.0.1:<port>/json/list | jq -c '.[] | select(.type == "page") | {title, url}'`
2. Attach `session` with `language` `javascript`, `address` `127.0.0.1:<port>`, and `settings` naming one page:

```json
{ "type": "pwa-chrome", "webRoot": "<served root>", "urlFilter": "<page URL pattern>" }
```

`effect/ui` pages have a second inspector:
- Frames, closures, and heap snapshots -> `pwa-chrome`
- MVU history and dispatched messages of a running page -> `@effect/ui-devtools` MCP at `http://127.0.0.1:4774/mcp`
