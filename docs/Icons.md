# [ICONS]

Image sources of products and libraries, and builds deriving each host form from them.

Use `assets/iconography/<host>/README.md` for each host's native icons, captures, guidance, and third-party examples

## [01]-[SOURCES]

Packages keep image sources as SVG masters in `icons/` at their package root:
- `icons/` holds one flat file per glyph, named by what it stands for or by its typed key, with no raster or copy
- Optical sizes of a glyph sit beside it as `<name>-<px>.svg`, and `IconFamily` renders each target width from the master drawn for it
- Host formats no SVG states (`.ghicon`, Blender `.dat`) sit in `icons/` as their host reads them
- `icons/mark.svg` is a product's mark, one master for its plugin, extension, package, and site icons
- Masters draw in `currentColor`, and class `accent` marks parts each theme fills apart
- Libraries keep glyphs their own interface draws in their own `icons/`, and consumers reach each through its typed member
- Host libraries keep the default mark of their host family, as `@rasm/uxp` does for Adobe plugins, and a product passes its own where it differs
- Callers passing a master another package publishes resolve it through that package and name it as a build input

## [02]-[BUILDS]

Builds derive every host form from masters into build output, and no painted or raster form is tracked:
- `resvg` rasterizes and `usvg` writes themed SVG
- Build theming writes each host color over `currentColor` and part classes as a stylesheet both CLIs read, for all hosts but Grasshopper 2
- `IconFamily` of `@rasm/iconography` loads a drawing with the optical sizes beside it (`IconFamily.load`) or a folder as one family per stem (`IconFamily.loadLibrary`)
- `IconTheme` and `Frame` style and place an icon, and `Renderer` draws it as PNG, bitmap, SVG or vector ink over `Resvg.layer`
- Themes hold a light and a dark color per paint, `mode` draws one of them, and an SVG drawn without a mode follows the page
- `Renderer.driver` turns any program's own drawing functions into a `Renderer`, as `resvg-napi/helpers` in a browser, which no package here builds
- Programs drawing icons depend on `resvg-napi`, and those writing icon fonts on `opentype.js`
- Frames with `snap` fit strokes and edges to whole pixels, and draw a master as it is where it holds a gradient, picture, mask, blend or faded shapes that overlap
- `opacity` of a rendition fades a drawing as a whole, where an alpha in its color counts twice wherever two shapes overlap
- `Ico.render` and `Icns.render` draw each size a container holds, and `iconFont` writes one font with a palette per mode
- `SpriteSheet.create` writes one symbol per icon, its ids renamed and its styles in an `@scope` of that symbol
- `SpriteSheet.create` with `url` makes each `SpriteSymbol.href` name the file its sheet is served from
- Colors come from `UxpManifest.hosts` (`@rasm/uxp/manifest`), `Darbast`, `ColorScheme` (`@rasm/color/theme/scheme`), or `config.brand`
- `webIcons` (`@rasm/iconography/web`) renders `favicon.ico`, adaptive `icon.svg`, `apple-touch-icon.png`, and manifest icons
- Maskable icons inscribe ink in the W3C safe zone, a centered circle of radius 2/5, and monochrome entries reuse `any` files
- `magick` draws a themed SVG once per ICO size. Prefix its path with `rsvg:`, as ImageMagick hands other SVG paths to an installed Inkscape
- Hosts theming at run time (Blender preview tint, Apple template rendering) read an untinted master

Each host form, its build owner, and files it writes:

| [INDEX] | [HOST]        | [OWNER]                                              | [WRITES]                                               |
| :-----: | :------------ | :--------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Apple         | `@rasm/nx-swift/icons`, `actool`                     | `AppIcon.icon`, `Assets.car`, `.icns`, `ImageResource` |
|  [02]   | Adobe UXP     | `@rasm/uxp/vite.node`                                | Plugin and panel PNGs per theme and scale              |
|  [03]   | Rhino         | `Darbast`                                            | Theme pairs, `PlugIn.ico`, `icon.png`, `.rui`          |
|  [04]   | Grasshopper 2 | `Darbast`                                            | Embedded `<TypeName>.ghicon` and `mark.ghicon`         |
|  [05]   | Blender       | `rasm.addons.icons`                                  | Previews tinted per place                              |
|  [06]   | Chrome        | `@rasm/web-extension/vite.node`                      | Manifest PNG sizes                                     |
|  [07]   | Web           | `@rasm/web-hosting/vite/site-icons.node`             | ICO, adaptive SVG, touch and manifest PNGs, links      |
|  [08]   | Claude Code   | `@rasm/nx-claude-code`                               | `.claude-plugin/icon.png` from static plugin marks     |

## [03]-[APPLE]

Apple targets compile asset catalogs at their target root, where Xcode's app template places them, and Icon Composer documents from build output:
- `AppIcon.icon` is the Icon Composer document `ASSETCATALOG_COMPILER_APPICON_NAME` names, read from `.artifacts/swift/<project>/`
- Inferred `codegen` targets write it from `icons/mark.svg` at the project root before each target compiling the app
- `IconComposer.create` (`@rasm/iconography/formats/icon-composer`) writes the ink as filled layer `Assets/mark.svg`, as `actool` reads plain fills
- Layers stroke at `stroke` of their canvas, every stroke scaled from the master's one width, and a master of mixed widths fails
- Layers span `extent` of the document's 1024 points with the ink centroid on the canvas center, and each theme color fills its own layer
- `@rasm/nx-swift/icons` defaults `stroke` and `extent` to repository rules no Apple source states
- `Assets.xcassets` holds glyphs views draw, each imageset read through its generated `ImageResource` member
- Imagesets reading a mark hold a relative Git symlink to its master, and imagesets of a brand glyph hold its file
- Xcode resources phases and SwiftPM `.process` run `actool`

## [04]-[ADOBE]

UXP plugins draw every icon in Spectrum 2 outline, whatever set a host's own glyphs use:
- Glyphs are `currentColor` outlines at one 1.5-unit stroke, round caps and joins, and 1.5-unit corner rounding, with no fill, color, plate, or text
- Stroke centerlines sit on quarter units, the subdivision Spectrum 2 states for its 1.5-pixel stroke
- Marks draw on Spectrum 2's 20-unit canvas inside its 1-unit safe area, panel glyphs on the host's 23-unit grid around it
- `UxpManifest.iconGrids` sets bounds per species; `@rasm/uxp/vite.node` fails builds on `IconGrid.verify` (`@rasm/iconography/rendering/grid`) findings
- Plugin list icons are `pluginList` PNGs at 24 and 48 pixels of the mark, its 20-unit canvas centred at 1 and 2 pixels per unit
- Panel icons are `toolbar` PNGs at 23 and 46 pixels from `icons/<entrypoint id>.svg` of the plugin package, and a panel without one fails its build
- Icons paint black on light and white on dark at each host's glyph opacity, declared in `UxpManifest.hosts` of `@rasm/uxp/manifest`
- Brand tiles, colored list icons, and copies of host glyphs stay out of every host form
- Acrobat add-ons run no UXP and register one 20 x 20 ARGB outline glyph per `app.addToolButton`, gray between theme icons `0x6F6F6F` and `0xC2C2C2`

## [05]-[RHINO]

Rhino plug-ins draw on transparency in Rhino 9's toolbar language, Open Color grays with one blue accent:
- Command faces and marks are 36-unit artboards with 1.5-unit strokes and round joins, 1 px at the 24 px button
- Strokes stay heavier than the 0.5-unit outlines of Rhino's own command glyphs, a third of a pixel at a 24 px button
- Command faces take their typed key as file name (`Lancet.svg`), and toolbars fall back to the mark for a command with none
- Linework paints `RhinoIconColor` in light and `RhinoIconDarkColor` in dark, and `RhinoIconPart` rows fill and outline one class each in both themes
- Plug-in `icons/` masters paint `<stem>.svg` and `<stem>_darkmode.svg` for Rhino assets and `.rui` writer
- `IconResource.PlugIn` reads the `mark.svg` pair for license, splash, and toolbar art
- Forms that cannot switch theme paint the mark in `RhinoPlugInIconColor`, a mid-tone clearing 3:1 on Settings backgrounds `#ffffff` and `#212121`
- `PlugIn.ico` stores mid-tone mark frames at 16, 24, 32, 48, and 256 px, matching every size `DescriptionType.Icon` snaps to
- Rhino requires the 256 px frame as a 32-bit PNG. The others are 32-bit bitmaps
- Yak icons are a 64 px `icon.png` of the mid-tone mark, as Package Manager draws one PNG on both themes
- Plug-ins declaring toolbars write `<TargetName>.rui` beside the `.rhp`, every toolbar inside a toolbar group so it shows on first load
- `.rui` icons embed the `_mac` or `_win` variant of a face for a plug-in supporting one platform, and the base face otherwise
- Library buttons read Rhino's stock glyph through `ResourceIds` where one names the action, at rest, as `_hot` marks hover and `_gray` disabled
- Pages without an icon draw `PlugIn.ico` through `PlugIn.Icon`

## [06]-[GRASSHOPPER_2]

Grasshopper 2 is the one host outside build theming, as its SVG reader colors only `gh:<Role>` paints and `currentColor`, turns arcs into straight lines, and drops rounded corners, classes, and transforms:
- `usvg` writes constant RGB and refuses `gh:` values
- Icons are `.ghicon` files the Grasshopper 2 Icon panel writes with arcs and named color roles
- Color roles (`Input`, `Output`, `Analysis`, `Symbolic`, `Foreground`) resolve per skin and canvas
- Icons draw on a 24-unit frame aligned to logical pixels, parameters as a hexagon with a glyph and components as free drawings
- `icons/<TypeName>.ghicon` embeds under its file name, and `DocumentObject.IconInternal` loads a component's icon with no code
- Value types read `<TypeName>.ghicon` before their key type's icon, and plug-ins read `mark.ghicon` before a letter disc
- One role icon serves light and dark canvases, with no `_darkmode` pair or second drawing
- Regions outline in their role's `Edge` shade, never black

## [07]-[BLENDER]

Blender extensions draw on Blender's UI icon grid in one white shape, and the theme decides every color:
- Glyphs draw on a 16-unit view box, Blender's 1600-unit icon document scaled, with 1-unit padding and 1-unit minimum features and lines
- Each glyph is one `currentColor` silhouette, secondary parts at lower opacity, toggle pairs hollow and filled, with no text, color, or Blender logo
- Built-in names (`icon='NAME'`) serve every concept Blender has a glyph for, as Blender recolors its own icons
- `Icons` loads each SVG once per registration through `bpy.utils.previews` `load(name, path, 'IMAGE')`, keeps alpha, and drops the untinted preview
- Previews draw untinted, and draws write glyph alpha in their text color, one preview per place, rewritten on a theme change
- Menus and pies tint by their item widget, dropdowns, operators, toolbar items, and toggles by their own, labels and flat buttons by region text
- Sidebar tab marks tint by `wcol_tab` text and set `bl_icon_value` on every panel of their category, as a tab takes its first panel's icon
- Tabs with a mark keep a readable `bl_category`, and compact tabs show it as their tooltip
- Toggles on, chosen enum rows, and depressed operators take selected text, and highlighted gizmos take the region's highlighted text
- Hover keeps a layout button's resting tint, as Blender reruns no layout draw on hover and draws preview pixels as written
- Toolbar tools take `.dat` triangle icons, the one form Blender's toolbar draws, by built-in name (`ops.generic.select_box`) or `icons/<name>.dat`
- Tool icons keep Blender's accents (green adds, red removes, purple edits, orange selects), and Blender inverts their lightness in light themes
- Previews free with their collection at unregister, and a name the collection holds refuses a second `load`
