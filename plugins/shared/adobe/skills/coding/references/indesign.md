# [INDESIGN]

Typings declare DOM classes as interfaces, and `instanceof` matches only exact classes (`Rectangle instanceof PageItem` reads false). A member their prototype declares, or `constructorName`, discriminates instances.

## [01]-[MEMBERS]

DOM members are native accessors on class prototypes:
- `app.menuActions.everyItem().getElements()` lists every menu action with `name`, `area`, `id`, `enabled`, and `checked`
- Prototypes hold `constructorName`, `equals`, `toSource`, `toSpecifier`, and `toString` beside object model members
- `.properties` invokes every getter in one call, so classes with crashing getters read field by field
- Find/Change drop-shadow and inner-shadow `angle`, `distance`, `xOffset`, and `yOffset` getters crash without a native owner
- Storage entry getters return promises encoders refuse, and `String(entry.url)` serializes an entry
- `Panel.visible` writes apply after script return; reads during that script return prior values
- `MenuAction` `enabled` and `checked` read slowly per action; `everyItem()` reads `name`, `area`, and `id` in one bulk call
- `placeGuns.loadPlaceGun` fails with `"Import failed."` in a windowless document, and a loaded place gun selects `PLACE_CURSOR_TOOL`
- `ToolBox.AFTER_ATTRIBUTE_CHANGED` is `afterAttributeChanged` on module `ToolBox`
- `UITools` holds members `indesign-uxp-types` omits, read from the live module

## [02]-[SPECIFIERS]

Collection members are specifiers resolving on each read; unmatched lookups return a specifier with `isValid` false:

```ts
import type { InDesignDOMObject } from 'adobe:indesign';

const owning =
    <A>(member: keyof A & string) =>
    <T>(value: T): value is T & A =>
        Predicate.hasProperty(value, 'toSpecifier') && Predicate.hasProperty(value, member);

const isDomObject = owning<InDesignDOMObject<unknown>>('toSpecifier');
const readIdKind = flow(String.match(/([^/(]+)\[@id=\d+\]$/u), Option.flatMap(Array.get(1)));

const resolve = Effect.fn('InDesign.resolve')(function* (path: string) {
    const { app, ScriptLanguage } = yield* InDesign;
    const refused = HostError.refused(`resolve ${path}`);
    const kind = readIdKind(path);
    const matches = (each: unknown): each is InDesignDOMObject<unknown> =>
        isDomObject(each) && each.isValid && (Option.isNone(kind) || Equal.equals(readIdKind(each.toSpecifier()), kind));
    return yield* Effect.try({
        try: (): unknown => app.doScript('resolve(arguments[0])', ScriptLanguage.JAVASCRIPT, [path]),
        catch: refused,
    }).pipe(
        Effect.map(Array.ensure),
        Effect.filterOrFail((found) => found.every(matches), () => refused()),
    );
});
```

`InDesign` is a service over `adobe:indesign`, and specifier steps read `/<kind>[@id=<n>]`, `[<n>]`, `[@name="<name>"]`, or a `(<A> to <B>)` range:
- ExtendScript `resolve` on `[@id=<n>]` returns any object holding that id, so `readIdKind` compares its class
- Native getters (`constructorName`, `length`) crash InDesign with a class prototype as receiver, and `owning` tests membership alone
- `everyItem` discriminates collections, `documentOffset` a `Page`, `spreadHidden` a `Spread`, and `itemLayer` a `PageItem`
- `getElements()` returns concrete classes and throws on invalid specifiers
- Empty collections resolve as `undefined`, which `resolve` refuses, and `everyItem().getElements()` on a known collection returns `[]`

| [INDEX] | [NEED]                     | [FORM]                                         | [REASON]                                    |
| :-----: | :------------------------- | :--------------------------------------------- | :------------------------------------------ |
|  [01]   | Member by position or name | `item(index)`, negative from end, or name      | `collection[index]` reads `undefined`       |
|  [02]   | Every member as array      | `everyItem().getElements()`                    | Collections have no iterator                |
|  [03]   | One field of every member  | `everyItem().<field>`, one call per field      | Array at any count, `.properties` reads all |
|  [04]   | Same object across reads   | `equals`                                       | Repeated reads differ under `===`           |
|  [05]   | Address held across calls  | `id`, or `toSpecifier()` after `getElements()` | `item(index)` specifiers shift on insert    |
|  [06]   | Address of text range      | `toSpecifier()` and `resolve`                  | `Character`, `Word`, `Paragraph` lack `id`  |
|  [07]   | Style inside group         | Specifier step per group                       | Groups can repeat one style name            |
|  [08]   | Active document            | `Effect.try` over `app.activeDocument`         | Throws with only windowless documents open  |

- `app.panels` holds an unresolvable member; `item(<index>)` reads `undefined`, and `everyItem()` throws in ExtendScript
- Removed objects keep `toSpecifier()`, read `isValid` false, and read empty `constructorName`
- `toSpecifier()` matches access form: `item(index)` positional, `itemByName` `[@name="<name>"]`, `itemByID` and `getElements()` `[@id=<n>]`
- Text specifiers are character spans shifting after earlier edits; `parentPage` reads `null` on pasteboard
- Parents discriminate by `constructorName` (`Character` for anchored items, `Spread` or `MasterSpread` for top-level items)
- ExtendScript invoked via `doScript` keeps its own `scriptPreferences`
- `app.selection` throws when `app.windows.length` reads 0 (windowless documents included)

## [03]-[FIELDS]

Enumerators are objects: `===` between reads of one member is false, `JSON.stringify` yields `{}`, and `String` yields the member name. Each `Enumeration` exposes upper snake, camel, and lowercase keys (`CENTER_ALIGN`, `centerAlign`, `centeralign`). Input names an enumerator by member and an object by specifier, and `equals` compares enumerators (`Justification.CENTER_ALIGN.equals(value)`).

Refusals throw one field at a time with expected type (`"Expected Unit or Leading enumerator"`). `JSON.stringify` replacers write enumerators by name, collections as type/specifier/length, and DOM objects as type/specifier/name/`valid`.

- `indesign-uxp-types` documents field ranges as `(Range: <min> to <max>)` and collection element classes as `@collection <class>`
- Enumerator aliases of one value (`FARSI_DIGITS`, `FULL_FARSI_DIGITS`) keep the held member when both match under `Equal.equals`
- `add()` takes required arguments alone, and fields assign afterward, as `.properties` silently drops refused keys
- `add(record)` throws `"Invalid parameter."` or `"Data is out of range."` without naming fields, dropping unknown keys and nested refusals
- `documents.add(false, undefined, { documentPreferences: { pageWidth, pageHeight } })` accepts 1 to 15552 points
- Existing documents refuse `pageWidth` or `pageHeight` below 73 points
- Swatch fields take a swatch name; style fields take a style object
- `appliedFont` accepts `Font`, `"<family>\t<style>"`, or family name preserving `fontStyle`, and on styles reads `Font`, family string, or `null`
- Absent font families throw on `appliedFont` writes; absent styles write a missing face

## [04]-[TRANSACTIONS]

Throws inside an undo step roll back every change across open documents and record no undo entry. Top-level plugin `app.doScript(<fn>, ScriptLanguage.UXPSCRIPT, ...)` can hang InDesign on a callback the fenced plugin thread never enters; ExtendScript source calls and nested function calls complete. Open menus, dialogs, and drags block peer calls until dismissed:

| [INDEX] | [WORK]                 | [FORM]                                                              |
| :-----: | :--------------------- | :------------------------------------------------------------------ |
|  [01]   | Read                   | DOM call, or ExtendScript source text via `doScript`                |
|  [02]   | Write with no UXP code | ExtendScript source text under `ENTIRE_SCRIPT` around function step |
|  [03]   | Write from plugin      | Function `doScript` nested inside ExtendScript `$.sleep` call       |
|  [04]   | Savepoint inside write | Function `doScript` nested inside outer transaction                 |
|  [05]   | Rolled-back read       | ExtendScript source text around throwing function `doScript`        |
|  [06]   | Write from script      | Top-level function `doScript` under `ENTIRE_SCRIPT`                 |

`runInUndoStep` takes a synchronous body inside a UXP script, a nested step, or a plugin callback an ExtendScript `doScript` call wraps. Its throw triggers host rollback, `outcome` keeps the typed failure, and documents the body opened close on failure:

```ts
const runInUndoStep = Effect.fn('InDesign.runInUndoStep')(function* <A, E, R>(label: string, body: Effect.Effect<A, E, R>) {
    const { app, SaveOptions, ScriptLanguage, UndoModes, UserInteractionLevels } = yield* InDesign;
    const services = yield* Effect.context<R>();
    const outcome = yield* Deferred.make<A, E>();
    const refused = HostError.refused(label);
    const opened = app.documents.everyItem().id;
    const settle = (error: HostError) =>
        Effect.flatMap(Deferred.poll(outcome), (done) => Effect.flatten(Effect.fromOption(done, () => error)));
    const step = body.pipe(Deferred.into(outcome), Effect.andThen(Deferred.await(outcome)), Effect.asVoid);
    yield* preserve(app.scriptPreferences, { userInteractionLevel: UserInteractionLevels.NEVER_INTERACT });
    return yield* Effect.try({
        try: () => app.doScript(() => Effect.runSyncWith(services)(step), ScriptLanguage.UXPSCRIPT, [], UndoModes.ENTIRE_SCRIPT, label),
        catch: refused,
    }).pipe(
        Effect.catch((error) => Effect.andThen(settle(error), Effect.fail(error))),
        Effect.andThen(() => settle(refused())),
        Effect.onError(() =>
            Effect.forEach(
                Array.difference(app.documents.everyItem().id, opened),
                (id) => Effect.sync(() => app.documents.itemByID(id).close(SaveOptions.NO)),
                { discard: true },
            ),
        ),
    );
}, Effect.scoped);
```

- Bodies that await throw `Cause.AsyncFiberError` out of `Effect.runSyncWith` while their fiber runs on, so interrupt `error.fiber` before it edits outside the step
- Nested `doScript` calls act as savepoints inside their outer step, where `document.undo()` throws
- `document.undoHistory` lists step names newest first
- Throws rolling back plugin steps log `Uncaught JS Exception` at error in UXP logs; script steps log none
- Rollback restores documents and app-wide find/change and export preferences, leaving `app.scriptPreferences` and files on disk intact
- `app.modalState` reads true under Preferences dialog (plugin `doScript` drops writes silently) and ExtendScript dialogs (writes apply)

Rolled-back reads return values through outer variables, and `done` separates intentional rollback from failure, as a catch around a nested `doScript` loses the thrown value:

```ts
import type { InDesignDOMObject } from 'adobe:indesign';

const readBaseProperty = (target: InDesignDOMObject<unknown>, field: string) =>
    InDesign.use(({ app, ScriptLanguage }) => {
        const specifier = target.toSpecifier();
        return Effect.try({
            try: (): unknown =>
                app.doScript(
                    `var target = resolve(arguments[0]), field = arguments[1], value = null, done = false;
try {
    app.doScript(function () { target.clearOverrides(); value = target[field]; done = true; throw 0; }, ScriptLanguage.JAVASCRIPT, [], UndoModes.ENTIRE_SCRIPT);
} catch (error) { if (!done) throw error; }
value`,
                    ScriptLanguage.JAVASCRIPT,
                    [specifier, field],
                ),
            catch: HostError.refused(`${specifier} ${field}`),
        });
    });
```

- Argument lists mixing DOM objects and strings pass the object in every slot (`[app, "fullName"]` arrives as `[app, app]`), specifier strings stay
- DOM objects returned from a rolled-back step lose their specifier, and `toSpecifier()` read inside the step keeps it
- `activePage` takes a `Page` object, and a string assigned in ExtendScript crashes InDesign

## [05]-[PREFERENCES]

`app.scriptPreferences`, export preferences, and find/change preferences persist across scripts and sessions. Find/Change scopes save settable fields reading other than `NothingEnum.NOTHING`, reset preferences to `NOTHING` on acquire and release, and restore saved fields on release.

- `MeasurementUnits.POINTS` sets every measurement field to points; `AutoEnum.AUTO_VALUE` varies per field; unit strings (`'9mm'`) parse anywhere
- Plugin commands and panels hold `enableRedraw` false, `measurementUnit` `POINTS`, and `userInteractionLevel` `NEVER_INTERACT` under one permit
- Export preferences changed under `preserve` create no document undo step
- Scripts start at `INTERACT_WITH_ALL`; uncaught throws alert under `INTERACT_WITH_ALL` and `NEVER_INTERACT`
- `NEVER_INTERACT` turns PDF font embedding refusals into silent omissions and completes `createSubsetFont` and `menuAction.invoke()` without modals

## [06]-[GEOMETRY]

`resolve` returns coordinates in a named coordinate space independent of ruler units and origin. Top-left and bottom-right outer-stroke anchors give tight axis-aligned spread boxes for rotated, grouped, anchored, and pasteboard items:

```ts
import type { Page, PageItem } from 'adobe:indesign';

class Extent extends Schema.Class<Extent, { readonly brand: unique symbol }>('Extent')(Struct.Record(['top', 'left', 'bottom', 'right'], Schema.Finite)) {
    static readonly #union = Struct.makeReducer({ top: Number.ReducerMin, left: Number.ReducerMin, bottom: Number.ReducerMax, right: Number.ReducerMax });
    static readonly of = Effect.fn('Extent.of')((...placed: readonly (Page | PageItem)[]) =>
        InDesign.use(({ AnchorPoint, BoundingBoxLimits, CoordinateSpaces: { SPREAD_COORDINATES } }) =>
            Effect.try({
                try: () => {
                    const anchors = [AnchorPoint.TOP_LEFT_ANCHOR, AnchorPoint.BOTTOM_RIGHT_ANCHOR];
                    const corners = Array.cartesianWith(placed, anchors, (each, anchor): readonly (readonly [number, number])[] =>
                        each.resolve([anchor, BoundingBoxLimits.OUTER_STROKE_BOUNDS, SPREAD_COORDINATES], SPREAD_COORDINATES),
                    );
                    return Extent.make(Extent.#union.combineAll(corners.flat().map(([x, y]) => ({ top: y, left: x, bottom: y, right: x }))));
                },
                catch: HostError.refused(`extent of ${placed.map((each) => each.toSpecifier()).join(', ')}`),
            }),
        ),
    );
    get longestSide() {
        return Math.max(this.right - this.left, this.bottom - this.top);
    }
}
```

- `page.parent.resolve([[0, 0], page.index], CoordinateSpaces.SPREAD_COORDINATES, true)` locates a page's ruler origin in spread space
- `geometricBounds` orders `[top, left, bottom, right]` in ruler units; `page.bounds` reads spread points shifted by `zeroPoint`
- Anchored item geometry reads current after `parentStory.recompose()` or `document.recompose()`
- `spread.pageItems.everyItem().getElements()` lists front to back; `page.pageItems` lists base layer first
- `effectivePpi` reads per item of `allGraphics`, as bulk `everyItem().effectivePpi` returns `undefined`
- `marginPreferences.left` is inside margin on facing pages (`page.side` names which side)
- Anchor `resolve` on `Spread` includes pasteboard, and `Extent.of` over its pages reads a page-only extent

## [07]-[EXPORT]

Export reads persistent app-wide preferences and, under `NEVER_INTERACT`, rejects inputs silently by writing no file:

```ts
import type { Page, PageItem, PNGExportPreference, Spread } from 'adobe:indesign';

const hasBytes = Option.exists<Uint8Array>(({ byteLength }) => byteLength > 0);

const exportPng = Effect.fn('InDesign.exportPng')(function* (
    found: Page | Spread | PageItem,
    nativePath: string,
    longestSide: number,
    options: Partial<PNGExportPreference>,
) {
    const indesign = yield* InDesign;
    const { app, ExportFormat, PNGExportRangeEnum, PNGColorSpaceEnum, PNGQualityEnum } = indesign;
    const isDocumentPage = (each: Page | Spread | PageItem): each is Page => indesign.page(each) && indesign.spread(each.parent);
    const rangeFrom = ({ documentOffset }: Page, exportingSpread: boolean) => ({ pageString: `+${documentOffset + 1}`, exportingSpread });
    const { source, placed, range } = Match.value(found).pipe(
        Match.when(isDocumentPage, (each) => ({ source: each.parent.parent, placed: [each], range: rangeFrom(each, false) })),
        Match.when(indesign.spread, (each) => ({
            source: each.parent,
            placed: each.pages.everyItem().getElements(),
            range: rangeFrom(each.pages.firstItem(), true),
        })),
        Match.orElse((each) => ({ source: each, placed: [each], range: {} })),
    );
    const refused = HostError.refused(`PNG export of ${found.toSpecifier()}`);
    const exportResolution = yield* Extent.of(...placed).pipe(
        Effect.map((extent) => Math.min((longestSide * 72) / extent.longestSide, 2400)),
        Effect.filterOrFail(Number.isGreaterThanOrEqualTo(1), () => refused()),
    );
    yield* preserve(app.pngExportPreferences, {
        pngColorSpace: PNGColorSpaceEnum.RGB,
        pngQuality: PNGQualityEnum.MAXIMUM,
        transparentBackground: false,
        antiAlias: true,
        useDocumentBleeds: false,
        simulateOverprint: false,
        pngExportRange: PNGExportRangeEnum.EXPORT_RANGE,
        pngSuffix: '',
        exportingHiddenSpread: true,
        exportResolution,
        ...range,
        ...options,
    });
    yield* Effect.try({ try: () => source.exportFile(ExportFormat.PNG_FORMAT, nativePath), catch: refused }).pipe(
        Effect.andThen(readBytes(nativePath)),
        Effect.filterOrFail(hasBytes, () => refused()),
    );
}, Effect.scoped);
```

`indesign.page` and `indesign.spread` are `owning` predicates on `InDesign`, and `isDocumentPage` excludes `MasterSpread` pages.

- `exportResolution` takes 1 to 2400 ppi and persists across sessions, with one pixel per point at 72 ppi
- `pngExportRange` and `pageString` enter together, as a leftover `pageString` produces an empty export
- `PageItem.exportFile` ignores page ranges and writes nothing for zero-area items; exports compose automatically and omit hidden items
- Native writes accept any absolute path except files directly inside `/tmp` or `/private/tmp` (`"Cannot find the folder"`)

## [08]-[TEXT]

Text getters return a range's first-run value; `textStyleRanges.everyItem().<field>` returns one value per run (a `SpecialCharacters` enumerator for lone special characters):

| [INDEX] | [NEED]                       | [FORM]                                             | [REASON]                                      |
| :-----: | :--------------------------- | :------------------------------------------------- | :-------------------------------------------- |
|  [01]   | Override presence            | `textHasOverrides(StyleType.PARAGRAPH_STYLE_TYPE)` | Text, paragraph, word hold it; story lacks it |
|  [02]   | Style applied, overrides cut | `appliedParagraphStyle` assignment                 | Matches `applyParagraphStyle(style)`          |
|  [03]   | Character overrides kept     | `applyParagraphStyle(style, false)`                | Paragraph-level overrides clear               |
|  [04]   | Overset characters           | `story.length` less frame `characters.length`      | `overflows` returns boolean alone             |
|  [05]   | Anchored object position     | `U+FFFC` in `story.contents`                       | Marker is one character                       |

- GREP styles can leave `appliedCharacterStyle` as `[None]` and one `textStyleRange` across mixed formatting, where `appliedNestedStyles` names them

## [09]-[GREP]

`findWhat`, `grepExpression`, and `changeTo` accept native strings unchanged; invalid patterns can return zero matches without throwing:

| [INDEX] | [PATTERN]                    | [GREP_READS]                           | [GREP_FORM]                              |
| :-----: | :--------------------------- | :------------------------------------- | :--------------------------------------- |
|  [01]   | `\uXXXX`, surrogate pairs    | `\u` as uppercase, pairs match nothing | `\x{XXXX}`, `\x{1F600}`                  |
|  [02]   | `\p{L}`, `\p{N}`, `\p{P}`    | Lowercase alone, nothing, nothing      | `\p{Letter}`, `\p{Number}`               |
|  [03]   | `[a-z\p{Lu}]`                | Property as literal characters         | `(?:[a-z]\|\p{Lu})`                      |
|  [04]   | `^`, `$` inside alternation  | Branch-order-dependent missed matches  | Lookaround per branch                    |
|  [05]   | `^`, `$` without `m`         | Paragraph start and end                | `(?-m)` opening pattern                  |
|  [06]   | `\d`, `\w`, `\b`             | Unicode digits, letters, boundaries    | Native form, ASCII classes when required |
|  [07]   | `i`, `s` flags               | No flags, `.` stops at `\r` alone      | `(?i)`, `(?s)` opening pattern           |
|  [08]   | `(?<=\$\|USD)`, `(?<!a\|bc)` | Invalid, alternatives differ in length | `(?:(?<=\$)\|(?<=USD))`, `(?<!a)(?<!bc)` |
|  [09]   | `(?<=a+)`                    | Invalid, unbounded lookbehind          | `a+\K` in GREP written directly          |
|  [10]   | `\n`                         | Forced line break U+000A alone         | `\r` ends paragraph                      |

GREP search and replacement sequence:
1. Reset find and change preferences to `NothingEnum.NOTHING`, then assign patterns, formatting, and inclusion options
2. Call `findGrep()`, returning `Text` subclasses and zero-length `InsertionPoint` hits
3. Read match text and `paragraphs.everyItem().contents` before mutating (cell and footnote indices count locally)
4. Call `changeGrep()`, treating its return array as unreliable (can return stale ranges or an empty array)

- `changeTo` supports `$0`-`$9`, `\r`, `\t`, `\n`, `\x{XXXX}`, `\U`, `\u`, `\L` and inserts `\1`, `$&`, `${1}`, `$$` literally
- `findChangeGrepOptions` holds no case flag, and inline modifiers (`(?i)`, `(?-i)`) set case
- Locked-layer and locked-story flags allow finding alone; hidden conditional text stays excluded
- `saveFindChangeQuery(name, SearchModes.GREP_SEARCH)` saves preferences without search scope
- Factory queries sit under `<app.filePath>/Presets/Find-Change Queries/<mode>/<$.locale>/`; user queries sit beside `scriptsFolder` parent
- `nestedGrepStyles.add({ grepExpression, appliedCharacterStyle })` attaches inheriting GREP styles to paragraph styles

## [10]-[FONTS]

`fontFamily` and `fontStyleName` name a face that splitting `Font.name` can misstate, and `location` holds a file path or a non-file label:

```ts
import type { Font } from 'adobe:indesign';

const readFontSource = Effect.fn('InDesign.readFontSource')(function* (face: Font, characters: string, subsetPath: string) {
    const { FontStatus } = yield* InDesign;
    const refused = HostError.refused(`subset of ${face.name}`);
    const readSubset = Effect.try({ try: () => face.createSubsetFont(characters, subsetPath), catch: refused }).pipe(
        Effect.andThen(readBytes(subsetPath)),
        Effect.filterOrFail(hasBytes, () => refused()),
    );
    return yield* face.status.equals(FontStatus.INSTALLED)
        ? Effect.filterOrElse(readBytes(face.location), Option.isSome, () => readSubset)
        : Effect.succeedNone;
});
```

- `app.fonts.itemByName` returns a valid specifier for a missing face, where `location` throws and `status` tells
- `subsetPath` is a scoped temporary file, and `createSubsetFont` runs under `NEVER_INTERACT`
- `postscriptName` selects one face inside a font collection
- `Font.checkOpenTypeFeature(<OpenTypeFeature>)` reports GSUB/GPOS features alone and omits applied `morx` features
- Variable faces expose `designAxesName` and `designAxesValues` (subsets drop axes); `designAxes*` on static faces throws (bulk reads included)
- Application fonts can repeat equal faces, and document vs application font objects for one face can compare unequal
- Point-size writes can reset `opsz`, so explicit optical-size coordinates follow them

## [11]-[PREFLIGHT]

`document.activeProcess` holds one live preflight process per document:
- `activeProcess` throws `"Preflighting is turned off for this document."` while `preflightOff` is true
- InDesign's idle task finishes `activeProcess` only while InDesign is the active application (regardless of App Nap), with no completion event
- `aggregatedResults` throws `"Aggregated Result for this process is not available."` while running, else returns `[name, profile, rows]`
- Rows hold `[depth, label, page, info, [key, value][]]` (1 category, 2 rule with count, 3 issue kind) and omit specifiers; empty rows mean no issues
- `app.preflightProfiles.everyItem().getElements()` finds a profile by name, as `itemByName('[Basic]')` reads invalid
- `preflightWorkingProfile` writes update the live process at once
- `app.preflightProcesses.add(document, profile)` ignores document options and completes via `waitForProcess()` while InDesign is inactive
- `waitForProcess()` disables and re-enables preflight globally and returns `false` on completion
- `activeProcess.waitForProcess()` returns `false` immediately without waiting
- `preflightEmbedWorkingProfile` reads on `app` alone (document `preflightOptions` throws)

## [12]-[SCRIPTS]

UXP scripts fire no timers:
- Clients discover installs via Launch Services for `.idjs` URLs and dispatch `do script` in `uxpscript`
- Runners switch to async mode when source contains `async ` or `await ` (strings and comments included) and reply empty; required modules escape
- `.idjs` files invoked by URL run sibling `require('./main.js')` bundles synchronously
- Large inline text runs nothing, and bundles load via `new Function('require', readFileSync(path, { encoding: 'utf-8' }))(require)`
- `fullName`, `filePath`, `File` getters, and `getTemporaryFolder()` return promises in UXP
- ExtendScript `resolve(<specifier>)[<field>].fsName` and `Folder.temp.fsName` read paths synchronously
- Script listeners survive script exit (reading `handler` or `properties` crashes InDesign); post-return DOM continuations crash InDesign

## [13]-[PLUGINS]

InDesign runs `main` of every enabled plugin at startup regardless of panel visibility, and timers continue running while hidden:
- Panels register Window menu actions, where commands and shortcuts bind none
- Floating panel tabs display `label` alone
- `adobe:indesign` re-exports `InDesignEventMap`; `Application` and `ToolBox` expose typed `AFTER_*` constants (`afterSelectionChanged`)
- `addEventListener` checks `<type>` against target `events`, fails 30625 with `captures: true`, and exposes no `withProperties` parameter
- Listeners of another context expose `id` and `eventType` alone
- Plugins register `target.eventListeners.add(type, handler, false, { name })` after removing a valid `itemByName(name)`, with no release
- Panel menu toggles invoke neither `show` nor `hide`; hidden panel listeners keep executing
- Reading `enabled` or `checked` on Character panel actions 26996 to 27015 crashes InDesign (bulk reads included)
- Once user `ID.json` exists, InDesign loads only its rows (absolute `path` rows load nothing)
- `UnifiedPluginInstallerAgent --remove` runs while InDesign is quit

Session-scoped loading from a script:
1. Call `pluginManager.createPlugin(folder, pluginManager.PLUGIN_TYPE_THIRD_PARTY_V2)`
2. Call `pluginManager.addPlugin(plugin, true)` (`2` indicates success)
3. Call `plugin.showPanel(<panel id>)` inside a `.then` callback to start its runtime after the script returns
4. Restart InDesign to load rebuilt code for that id, as `plugin.runtime.load()` and `disablePlugin` need every DOM call finished
