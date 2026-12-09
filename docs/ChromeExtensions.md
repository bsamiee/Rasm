# [CHROME_EXTENSIONS]

Chrome extension projects, from source to a Chrome Web Store item under review.

Use `docs/Infrastructure.md` for service account `chrome-web-store` and its access to publisher items

## [01]-[LAYOUT]

Extensions sit in `products/apps/chrome/<name>/`, each file stating one part of the extension or its store item:
- `manifest.json` — Manifest V3, with name and description read from `_locales/<locale>/messages.json`
- `vite.config.ts` — `chromeExtension()` of `@rasm/web-extension/vite.node`, bundling extension entries, `#/*?injection` scripts, and manifest icons
- `icons/mark.svg` — master of every icon, painted in `config.brand` of `package.json`
- `store.json` — listing and privacy answers of the store item, and its ID once the item exists
- `PRIVACY.md` — privacy policy the store item links, served by GitHub
- `README.md` — behavior a user receives

Extension code shares `@rasm/web-extension`:
- `ContentUi` draws content-script UI as a manual popover in a shadow root, restores page focus on close, and releases itself when removed
- `Zoom.forward` in the service worker and `Zoom.follow` in the content UI hold that UI at Chrome's own size under page zoom
- Surface carries `--page-zoom` and incognito `data-incognito`, read by `ContentUi`'s base stylesheet for `zoom` and `color-scheme`
- `localize` sets `lang` and `dir` from the extension's UI language and fills `data-message` elements from `_locales`
- `Shortcut.held` detects modifier-key clicks, and `ExtensionError` wraps browser extension API failures as Effect tagged errors

Suites sit in `tests/products/apps/chrome/<name>/`, and `*.media.ts` files of a suite write store images:
- `media(color, scenes)` of `@rasm/testing/playwright/media` takes 1 to 5 scenes and captures one 1280x800 `screenshot-<n>-<scene>.png` per scene
- Promo tiles `small-promo-tile.png` and `marquee-promo-tile.png` draw `icons/mark.svg` and the built manifest's name on `config.brand`
- Scenes with `shows` wait for the extension's transitions to finish, then pause its animations before capture

## [02]-[TARGETS]

`@rasm/nx-chrome` infers extension targets from `manifest.json`, and `@rasm/nx-playwright` infers `pack` on the media suite:

| [INDEX] | [TARGET]             | [EFFECT]                                                                  |
| :-----: | :------------------- | :------------------------------------------------------------------------ |
|  [01]   | `pack`               | `<Name>.zip` of unpacked build, or Playwright store images on media suite |
|  [02]   | `install`            | Unpacked build loaded into running Chrome through `chrome-devtools`       |
|  [03]   | `deploy`             | Store item updated to `store.json`, `PRIVACY.md`, and images, submitted   |
|  [04]   | `dry-run`            | Each change `deploy` makes, printed over files on disk                    |
|  [05]   | `nx-release-publish` | Tagged package uploaded through Chrome Web Store API, then submitted      |
|  [06]   | `attach`             | Package and store images attached to tag's GitHub release                 |

## [03]-[STORE]

`store.json` states what no other file states, and `deploy` derives every other field:
- `item` — item ID `deploy` writes after creating the item, committed with the project
- `category` and `description` — listing tab values
- `purpose` — single purpose description of the privacy tab
- `justifications` — one answer per field `<key> justification*` of the privacy tab, keyed by permission name
- `data` — data usage categories handled, each category box checked only where listed and every other box checked
- Homepage and support URLs come from `gh browse`, privacy policy URL from `PRIVACY.md`, and store icon from manifest icon `128`

## [04]-[DEPLOY]

`nx deploy <name>` drives Developer Dashboard in the owner's Chrome through `chrome-devtools --autoConnect` in a background tab it closes at completion:
- Items absent from `store.json` -> Add a new item uploads the package and writes the item ID into `store.json`
- Listing and privacy tabs -> read before edits, then differing fields and checkboxes update and save as draft
- Missing required fields or unknown fields -> run fails naming each field before changing any field or image
- Images -> changed pixel groups replace files, absent groups are removed, and screenshots upload under Global screenshots
- Changed, new, or draft items -> Submit for review
- `nx dry-run <name>` -> prints planned changes over files on disk without rebuilding, and items with no ID print only creation

## [05]-[RELEASE]

`nx-release-publish` uploads tagged packages under `CHROME_WEB_STORE_TOKEN` to publisher `CHROME_WEB_STORE_PUBLISHER`:
- Items lacking an ID in `store.json` are skipped with a message naming `deploy`
- Packages matching a published or pending revision are skipped
- Asynchronous uploads poll item status until completion
- New `manifest.json` permissions require justification updates through `deploy` once uploaded because Chrome Web Store API sets none
