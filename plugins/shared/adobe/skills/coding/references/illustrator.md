# [ILLUSTRATOR]

Illustrator loads UXP plugins under a feature flag and runs ExtendScript through Apple event `do javascript`, where `do script` runs an Actions panel action.

## [01]-[UXP_LOADING]

- Beta 31.1 enables third-party UXP by default. To enable it explicitly, set `<Feature name="EnableThirdPartyUXP" enabled="1" configurableInRelease="1"/>` under `Features` in `AIFeatures.cfg` beside the app before launch
- Illustrator scans `<folder>/<plugin>/manifest.json` for each folder value in the adjacent `UXPExtensionPath.json` object. Discovery runs no `main`. Illustrator ignores `PluginsInfo`
- Open Illustrator then UXP Developer Tools through Atelier. From the Mac checkout run `nx serve @rasm/atelier-illustrator --outputStyle=stream`. A successful `Plugin/load` returns a `pluginSessionId`
- Beta 31.1.0.212 registers the plugin but times out on `Plugin/load` even with both settings. Atelier then uses ExtendScript through `do javascript`, where `$` exists and `require` and `resolve` are absent
- Commands list under Window > Extensions once their plugin launches, including commands setting `hostUIContext.hideFromMenu`
- `uxp.host` throws on first read and holds no members afterward; `app.path` names the folder holding bundle `app.name`

## [02]-[UXP_DOM]

- `require('illustrator')` serves `illustrator-dom.js` returning `{ app }`; every call is synchronous, and enum values are strings
- Enums (`UserInteractionLevel`) and creatable classes (`ImageCaptureOptions`) sit on `globalThis`
- Repeated reads of one document, layer, artboard, or page item return distinct objects, so `fullName`, `uuid`, or index decides identity
- Page items hold `parentDocument` and `parent` layer, while layers and artboards hold no `parent`
- `document.getPageItemFromUuid(uuid)` locates page items by `uuid`
- `app.userInteractionLevel` held at `UserInteractionLevel.DONTDISPLAYALERTS` suppresses alerts
- `app.getSelectedToolName()` returns the active tool name and `app.selectTool(name)` selects a tool
- `document.exportFile` and `document.imageCapture` take a UXP storage `File` entry, and path or URL strings fail with error 1242 or 1220
- `document.imageCapture(file, bounds, new ImageCaptureOptions({ resolution, transparency, antiAliasing }))` captures one rect

## [03]-[EXTENDSCRIPT_DOM]

Apple event `do javascript` returns its last expression as Unicode text (`utxt`). Events sent before Illustrator finishes opening fail with `-600` or time out; sending the `launch` Apple event returns once Illustrator accepts events:

| [INDEX] | [NEED]                 | [FORM]                                        | [REASON]                                              |
| :-----: | :--------------------- | :-------------------------------------------- | :---------------------------------------------------- |
|  [01]   | Class of value         | `typename` (`Document`, `Layers`, `PathItem`) | `Object.prototype.toString` reads `[Document <name>]` |
|  [02]   | Member by name         | `getByName(name)`                             | Absent name throws; no `itemByName` or `isValid`      |
|  [03]   | Member by position     | `collection[index]`                           | Out-of-bounds index throws 1200 `MRAP`                |
|  [04]   | Item held across calls | `uuid`, then `getPageItemFromUuid(uuid)`      | Repeated reads compare `===` true in ExtendScript     |
|  [05]   | Active document        | `app.activeDocument`                          | Throws with no document open                          |

- Name documents by `fullName` (unique where `name` repeats, `/Untitled-1` when unsaved), page items by `uuid`, artboards and layers by index
- Coordinates use points under `app.coordinateSystem` `DOCUMENTCOORDINATESYSTEM` with `y` growing upward from the first artboard's bottom edge
- `pathItems.rectangle(top, left, width, height)` places items with `position` `[left, top]` and `geometricBounds` `[left, top, right, bottom]`
- ExtendScript holds no listener API (`app.addEventListener` is `undefined`), and `$.dictionary` reads `null`
- `app.preferences` getters return varying values for absent keys and write them, so `preferenceExists(key)` guards each read
- `Adobe Illustrator Prefs` rewrites whole at quit, discarding edits made while Illustrator runs
- `AIAgenticSystem.aip` serves MCP at `/v1/mcp` on the first free port in `127.0.0.1:18412`-`18422` by start order across builds
- MCP requests authenticate with `plugin/AIMCPServer/AuthToken` of `Adobe Illustrator Prefs` hex-decoded to UTF-8, and fail with an `Origin` header

## [04]-[UNDO_AND_ERRORS]

`app.undo()` in a subsequent call reverts every change from one `do javascript` call:
- Throws preserve prior edits and leave their step on the undo stack
- `app.undo()` inside a call reverts that call and its prior step
- `document.close(SaveOptions.DONOTSAVECHANGES)` closes without prompting

ExtendScript `Error` numbers:

| [INDEX] | [NUMBER] | [RAISED_BY]                                                        |
| :-----: | :------: | :----------------------------------------------------------------- |
|  [01]   |   1302   | Absent name, or `app.activeDocument` with none open                |
|  [02]   |   1239   | Number outside property range                                      |
|  [03]   |   1226   | String written to enumeration property                             |
|  [04]   |   1224   | Non-number written to numeric property                             |
|  [05]   |   1200   | Internal refusal (`an Illustrator error occurred: <n> ('<code>')`) |
|  [06]   |    54    | Uncaught `Error` (`Uncaught JavaScript exception: <message>`)      |
|  [07]   |    45    | Read of removed item                                               |
|  [08]   |    25    | Syntax beyond ES3                                                  |
|  [09]   |    21    | Member read on `undefined` or `null`                               |
|  [10]   |    9     | Reserved word as unquoted name                                     |
|  [11]   |    4     | Unterminated string constant                                       |
|  [12]   |    2     | Undeclared identifier                                              |
|  [13]   |    1     | `new Error(<message>)` from source                                 |

- Four-character codes in 1200 messages read reversed (`MRAP` is `PARM`, bad parameter)

## [05]-[EXPORT_AND_TEXT]

ExtendScript export entrypoints:

| [INDEX] | [OUTPUT]                            | [CALL]                                                                        |
| :-----: | :---------------------------------- | :---------------------------------------------------------------------------- |
|  [01]   | PNG, SVG, and vector formats        | `document.exportFile(file, ExportType.<TYPE>, new ExportOptions<TYPE>())`     |
|  [02]   | PDF                                 | `document.saveAs(file, new PDFSaveOptions())`                                 |
|  [03]   | Raster of rect                      | `document.imageCapture(file, rect, new ImageCaptureOptions())`                |
|  [04]   | Artboards at scale                  | `document.exportForScreens(folder, ExportForScreensType.SE_PNG24, options)`   |
|  [05]   | Document, artboard, or item at size | Active `artboards.add(rect)`, then PNG24 `exportFile` with `artBoardClipping` |

- Compute rects from `artboardRect` or `visibleBounds`; PNG24 scale percent is `longestSide / max(rect[2] - rect[0], rect[1] - rect[3]) * 100`
- Remove added artboards and restore the active artboard index in `finally`
- Untitled documents read `fullName` `/Untitled-1` and empty `path.fsName`; `saveAs` renames the open document and marks it saved
- `exportForScreens` writes `<factor>x/<artboard name>.png` (falling back to parent when target folder is missing); resolutions range 72 to 2400
- `app.textFonts` lists installed faces; `getByName(<PostScript name>)` returns one `TextFont` with `name`, `family`, and `style`
- `textFrames.add()` defaults to `MyriadPro-Regular`; `textRange.characterAttributes` takes `textFont` and `size` in points
- `createOutline()` on a duplicate frame returns a `GroupItem` with glyph outline `geometricBounds`
