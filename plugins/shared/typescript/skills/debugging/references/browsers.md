# [BROWSERS]

Pages under js-debug's Chrome configuration, which reads a page URL as a file under `webRoot`.

## [01]-[LAUNCH]

`session` launch with `url` `http://<host>:<port>/<path>`, `cwd` the folder served at the URL root, `breakpoints` in its sources, and `settings` `{"runtimeArgs": ["--headless=new"]}` starts Chrome on a scratch profile and opens the page:
- `cwd` is `webRoot`, so `http://<host>:<port>/out/page.js` reads `<cwd>/out/page.js` and its map
- `--headless=new` opens no window but adds a Dock tile at each launch on macOS, and its absence opens a window
- `file://` pages load no module script, so the folder takes a local server

## [02]-[ATTACH]

Browsers started with `--remote-debugging-port=<port>` on a scratch `--user-data-dir` serve every page on that port:
1. `curl -s http://127.0.0.1:<port>/json/list | jq -c '.[] | select(.type == "page") | {title, url}'` lists pages
2. `session` attach with `language` `javascript` and `address` `127.0.0.1:<port>` uses the `settings` object below to match the page

    ```json
    {"type": "pwa-chrome", "webRoot": "<folder served at the URL root>", "urlFilter": "<page URL pattern>"}
    ```

Page `websocket` attaches bind no TypeScript line, as js-debug reads the page as a Node target and frames name its sources by relative path.
