# [CHROME_EXTENSIONS]

Chrome extension projects, from source to a Chrome Web Store item under review.

Use `docs/Infrastructure.md` for service account `chrome-web-store` and its access to publisher items

## [01]-[LAYOUT]

Extensions sit in `products/apps/chrome/<name>/`, each file stating one part of the extension or its store item:
- `manifest.json` — Manifest V3, with name and description read from `_locales/<locale>/messages.json`
- `vite.config.ts` — plugins `extensionVite()` of `@rasm/web-extension/vite.node`, building each file the manifest names and imports ending in `?script` or `?function`
- `<folder>/page.ts` — entry module for the page the manifest names `<folder>/page.html`
- `icons/mark.svg` — master of every icon, painted in `config.brand` of `package.json`, unless `icon` of `extensionVite` names another `file`, `theme` or `frame`
- `store.json` — listing and privacy answers of the store item, and its ID once the item exists
- `PRIVACY.md` — privacy policy the store item links, served by GitHub
- `README.md` — behavior a user receives

Extension code shares `@rasm/web-extension`, one operation per subpath:
- `ExtensionOverlay.open` draws over a page as a manual popover in a shadow root, closed to page scripts unless `mode` opens it
- `ExtensionOverlay` returns page focus on close, gives a frame's keyboard back to the page, and leaves the page once its closing motion ends
- `deferred` lays an overlay out unseen and inert until `reveal`, so a frame inside it paints first
- `ExtensionOverlay` sits inside the modal dialog or full-screen element that leaves the rest of the page inert, and moves as either opens, closes or leaves
- `ExtensionOverlay.open` answers `None` where nothing can be drawn, as over a full-screen video
- `ExtensionOverlay.close` closes the open overlay of a tag and says whether one was, so one shortcut opens and closes
- `embed` of an overlay shows a page of the extension in a frame, keeps what is typed until that page is drawn, and closes on a press outside the frame
- `embed` centers the frame and its `::before` backdrop in a transparent popover over the whole page. Set `--frame-top`, `--frame-inline-size`, `--frame-block-size` and `--frame-radius` on the popover to place and size both together
- `ExtensionFrame.tab` gives an embedded page its host tab, a page opened in a tab its own tab, and a popup the active tab. `close` dismisses the overlay, closes the extension tab or dismisses the popup. The page's `<html>` carries `data-embedded` and `data-incognito` when each applies
- An embedded page speaks to the overlay through a port. `reveal` shows the overlay and returns what was typed while the page loaded. `resize` writes `--frame-block-size` on the popover
- `ExtensionFrame.run` mounts an `effect/ui` component, sends it `messages`, handles its events in order and closes the page if the view fails. An embedded view reports its document height and reveals the overlay on its first paint
- `ExtensionOverlay` sets `--page-zoom` and incognito `data-incognito` on its popover, which its base stylesheet reads for `zoom` and `color-scheme`
- `ExtensionOverlay.forwardPageZoom` in the service worker sends each zoom change to that overlay, which holds Chrome's own size under page zoom
- Content scripts cannot read their page's zoom, so an overlay opened without `zoom` asks that worker and stays unseen until it answers
- `localize` sets `lang` and `dir` from the extension's UI language, fills `data-message` elements, and writes `data-message-<attribute>` attributes
- `ExtensionAction` shows a badge, colors, title and icon for one tab or every tab, and says whether a press opens a popup, a side panel or nothing
- A badge's count stops at `limit`, 999 unless stated, as Chrome shows about four characters, and a count of 0 shows no badge
- `ExtensionAction.openPopup` opens a page as the popup of a tab without a press, until that tab loads another page
- `ExtensionAction.isPinned` follows whether the icon sits on the toolbar
- `openMenu` replaces the extension's menu, runs the `pick` of the row a person chose, and moves rows past the six Chrome shows for an icon under one more
- `ExtensionShortcut.list` keeps the assigned key as [Chrome's commands API](https://developer.chrome.com/docs/extensions/reference/api/commands) writes it, and reads the manifest suggestion for the [current platform](https://developer.chrome.com/docs/extensions/reference/api/runtime#type-PlatformOs) as a hotkey of `@tanstack/hotkeys`, which `DisplayShortcut` of `@rasm/web-ui` draws. In a manifest `Ctrl` means Command on macOS and `MacCtrl` means Control
- `ExtensionShortcut.openMissing()` opens Chrome's shortcuts page when any suggested key stands unassigned. Pass an effect to open a setup page of your own
- [Chrome skips automatic assignment](https://chromium.googlesource.com/chromium/src/+/main/chrome/browser/extensions/commands/command_service.cc) for keys another extension holds and for its own shortcuts such as `Ctrl+T`. A person can assign one at `chrome://extensions/shortcuts`
- `listen` runs an effect per Chrome event until its scope closes, starting inside the event so a user gesture still holds
- `ExtensionPort.open` decodes and encodes the messages of a port, and its type names an open port in a program's state
- `ExtensionStorage` reads and writes the items of a storage area by the fields of a schema, a refused item falling back to its own default, and its `schema` types the options page that edits them
- `values` of `ExtensionStorage` starts with the stored items and follows each change, and `changes` follows alone
- `ExtensionKeyValueStore.layer` serves a storage area as Effect's `KeyValueStore`
- `ExtensionError` wraps browser extension API failures as Effect tagged errors
- Vite builds each HTML file the manifest names. When the file is absent, [Vite's HTML hook](https://vite.dev/guide/api-plugin#transformindexhtml) adds a module script with the same stem (`page.html` loads `./page`). The module imports its styles and starts the page. Exports stay available to ordinary importers
- For an Effect page, import `runPage` from `@rasm/web-extension/run-page` and call `program.pipe(runPage)`. It sets the extension name as the title, localizes the document and runs the program in its own scope. The returned fiber carries the program's result or error
- Scripts of `content_scripts` build to one classic file each at the path the manifest states, and files under `public/` are copied as they are
- Style sheets, rule files, the managed storage schema and web resources stated by name are copied, while a pattern (`images/*`) names what the build or `public/` writes
- `import { path } from './ruler?script'` builds a classic script for `files` of `executeScript`, and `?function` each export of a module for `func`
- `UnpackedExtension` of `unpacked.node` loads a built folder into Chromium through Playwright, starts, reads and stops it, zooms its pages and opens it in Incognito
- `WebStoreClient` is the Chrome Web Store API as a service: upload, publish, staged rollout, rollback, ratings, reviews, and metrics
- `WebStoreClient.layer` takes a publisher ID and an access token, and `layerConfig` both as Effect `Config`, which names the setting a deployment lacks
- `WebStoreDashboard` sets what that API cannot: a new item, its listing, privacy answers, and images

Suites sit in `tests/products/apps/chrome/<name>/`, and `*.media.ts` files of a suite write store images:
- `ChromeExtension.test(folder)` of `@rasm/testing/playwright/chrome-extension` runs one Chromium per worker and loads the built folder per test
- Tests fail on console warnings and errors, uncaught errors, failed requests, answers of 400 and above, and service worker errors
- `problems.expect(/<pattern>/v)` states a problem its test causes, which fails when that problem never comes
- `extension.triggerAction`, `dispatchCommand` and `openPopup` start the extension, and `readAction` reads its badge and title
- `extension.setZoom(page, 2)` zooms the tab of that page alone, and returns once the page is drawn at that size
- `extension.openIncognito` answers the page of a new Incognito window and the extension running there, with a worker of its own in `split` mode
- `extension.stopWorker` stops the service worker, `startWorker` starts and returns it, and `evaluate` runs in the isolated world of a page
- `storeMedia({ folder, mark, color, font }, scenes)` captures 1 to 5 scenes as 1280x800 `screenshot-<n>-<scene>.png`
- Promo tiles `small-promo-tile.png` and `marquee-promo-tile.png` draw `mark` and the built manifest's name on `color`
- Each scene's `after` drives the page and extension, and capture waits for fonts and images in every frame, then disables animations

## [02]-[TARGETS]

`@rasm/nx-chrome` infers extension targets from `manifest.json`, and `@rasm/nx-playwright` infers `pack` on the media suite:

| [INDEX] | [TARGET]             | [EFFECT]                                                                  |
| :-----: | :------------------- | :------------------------------------------------------------------------ |
|  [01]   | `pack`               | `<Name>.zip` of unpacked build, or Playwright store images on media suite |
|  [02]   | `install`            | Unpacked build loaded into running Chrome, which keeps it over a restart  |
|  [03]   | `deploy`             | Store item updated to `store.json`, `PRIVACY.md`, and images, submitted   |
|  [04]   | `dry-run`            | Each change `deploy` makes, printed over files on disk                    |
|  [05]   | `nx-release-publish` | Tagged package uploaded through Chrome Web Store API, then submitted      |
|  [06]   | `attach`             | Package and store images attached to tag's GitHub release                 |

Releases state how a version goes out as options of `nx-release-publish`, in `nx.targets` of the extension's `package.json` or on the command line:
- `deployPercentage` — share of users the version reaches first, the dashboard's own value where omitted
- `staged` — approved version waits for its publisher, in place of going out on approval
- `blockOnWarnings` — any warning of the store fails the submission

## [03]-[STORE]

`store.json` states what no other file states, and `deploy` derives every other field:
- `itemId` — item ID `deploy` writes after creating the item, committed with the project
- `category` and `description` — listing tab values
- `purpose` — single purpose description of the privacy tab
- `justifications` — answers to privacy tab fields `<key> justification*` by permission name, which `deploy` alone sets as the store API sets none
- `dataUsage` — data usage categories handled, each category box checked only where listed and every other box checked
- Homepage and support URLs come from `gh browse`, privacy policy URL from `PRIVACY.md`, and store icon from manifest icon `128`

## [04]-[DEPLOY]

`nx deploy <name>` drives Developer Dashboard in the owner's Chrome through `chrome-devtools --autoConnect` in a background tab it closes at completion:
- Items absent from `store.json` -> Add a new item uploads the package and writes the item ID `nx-release-publish` requires into `store.json`
- Listing and privacy tabs -> read before edits, then differing fields and checkboxes update and save as draft
- Missing required fields or unknown fields -> run fails naming each field before changing any field or image
- Images -> changed pixel groups replace files, absent groups are removed, and screenshots upload under Global screenshots
- Changed, new, or draft items -> Submit for review
- `nx dry-run <name>` -> prints planned changes over files on disk without rebuilding, and items with no ID print only creation
