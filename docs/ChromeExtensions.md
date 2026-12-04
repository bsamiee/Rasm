# [CHROME_EXTENSIONS]

Chrome extension projects, from source to a Chrome Web Store item under review.

Use `docs/Infrastructure.md` for service account `chrome-web-store` and its access to publisher items

## [01]-[LAYOUT]

Extensions sit in `products/apps/chrome/<name>/`, each file stating one part of the extension or its store item:
- `manifest.json` — Manifest V3, with name and description read from `_locales/<locale>/messages.json`
- `vite.config.ts` — `chrome(import.meta.dirname)` of `@rasm/vite/chrome-extension`, which builds the unpacked extension and its icons
- `icons/mark.svg` — master of every icon, painted in `config.brand` of `package.json`
- `store.json` — listing and privacy answers of the store item, and its ID once the item exists
- `PRIVACY.md` — privacy policy the store item links, served by GitHub
- `README.md` — behavior a user receives

Suites sit in `tests/products/apps/chrome/<name>/`, and `*.media.ts` files of a suite write store images:
- `media(color, scenes)` of `@rasm/testing/playwright` takes 1 to 5 scenes, the store's screenshot bounds, and captures one 1280x800 `screenshot-<n>-<scene>.png` per scene
- Promo tiles `small-promo-tile.png` and `marquee-promo-tile.png` draw `icons/mark.svg` and the built manifest's name on `config.brand`
- Scenes with `shows` wait for the extension's transitions to finish, then pause its animations before capture

## [02]-[TARGETS]

`@rasm/nx-distribution` infers each target from `manifest.json`, and `@rasm/nx-playwright` infers `pack--playwright` of the suite:

| [INDEX] | [TARGET]             | [EFFECT]                                                                          |
| :-----: | :------------------- | :-------------------------------------------------------------------------------- |
|  [01]   | `build--chrome`      | `<Name>.zip` of the unpacked build                                                |
|  [02]   | `install--chrome`    | Unpacked build loaded into the running Chrome through `chrome-devtools`           |
|  [03]   | `pack--playwright`   | Store images of each `*.media.ts` file                                            |
|  [04]   | `deploy--chrome`     | Store item set to `store.json`, `PRIVACY.md`, and images, then submitted          |
|  [05]   | `dry-run--chrome`    | Each change `deploy--chrome` makes, printed over the files on disk                |
|  [06]   | `nx-release-publish` | Tagged package uploaded through the Chrome Web Store API, then submitted          |
|  [07]   | `attach--gh`         | Package and images attached to the tag's GitHub release                           |

## [03]-[STORE]

`store.json` states what no other file states, and `deploy--chrome` derives every other field:
- `item` — item ID `deploy--chrome` writes after it creates the item, committed with the project
- `category` and `description` — listing tab values
- `purpose` — single purpose description of the privacy tab
- `justifications` — one answer per field `<key> justification*` of the privacy tab, keyed by the permission the field names
- `data` — data usage categories the extension handles, each category box of the privacy tab checked only where listed, and every other box checked
- Homepage and support URLs come from `gh browse`, the privacy policy URL from `PRIVACY.md`, and the store icon from manifest icon `128`

## [04]-[DEPLOY]

`nx deploy <name>` drives the Developer Dashboard in the owner's Chrome through `chrome-devtools --autoConnect`, in a background tab it closes at the end:
- Items absent from `store.json` -> Add a new item uploads the package, and the item ID goes into `store.json` once the item page opens, as later packages go through `nx-release-publish`
- Listing and privacy tabs -> both are read before any change, then each field and box differing from `store.json` is set and saved as a draft
- Required fields `store.json` lacks, or fields it states that neither tab shows -> the run fails naming each one before any field or image changes
- Images -> each group differing in pixels from build output takes its files, and a group build output lacks is removed, screenshots under Global screenshots
- Changed, new, or draft items -> Submit for review
- `nx dry-run <name>` -> each change prints over the packages and images on disk, running no build, and items with no ID print their creation alone

## [05]-[RELEASE]

`nx-release-publish` uploads a tagged package under `CHROME_WEB_STORE_TOKEN` to publisher `CHROME_WEB_STORE_PUBLISHER`:
- Items `store.json` states no ID for are skipped, naming `deploy--chrome`
- Packages a published or pending revision already holds are skipped
- Uploads the store processes later are read through the item status until the upload ends
- Permissions new to `manifest.json` take their justification from `deploy--chrome` once the package uploads, as no store API sets one
