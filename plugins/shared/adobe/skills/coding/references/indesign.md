# [INDESIGN]

Typings declare DOM classes as interfaces, and `instanceof` matches only exact classes (`Rectangle instanceof PageItem` reads false). Discriminate instances by a member their prototype declares or by `constructorName`.

## [01]-[MEMBERS]

DOM members are native accessors on class prototypes:
- `app.menuActions.everyItem().getElements()` lists every menu action with `name`, `area`, `id`, `enabled`, and `checked`
- Prototypes hold `constructorName`, `equals`, `toSource`, `toSpecifier`, and `toString` beside object model members
- Aggregate `.properties` invokes every getter before isolation is possible; read fields individually on classes with crashing getters
- Find/Change drop-shadow and inner-shadow `angle`, `distance`, `xOffset`, and `yOffset` getters crash without a native owner
- Encoders refuse promises returned by storage getters; serialize storage entry `url` via `String`
- `Panel.visible` writes apply after script return; reads during that script return prior values
- `MenuAction` `enabled` and `checked` read slowly per action; `everyItem()` reads `name`, `area`, and `id` in one bulk call
- `placeGuns.loadPlaceGun` fails with `"Import failed."` in a windowless document, and a loaded place gun selects `PLACE_CURSOR_TOOL`
- `ToolBox.AFTER_ATTRIBUTE_CHANGED` is `afterAttributeChanged` on module `ToolBox`
- `UITools` holds runtime members beyond `indesign-uxp-types`; read members directly from the module (bundled assistant `indesign.d.ts` is internal)

## [02]-[SPECIFIERS]

Collection members are specifiers resolving on each read; unmatched lookups return a specifier with `isValid` false:

```ts
import type { InDesignDOMObject } from 'adobe:indesign';

interface SpecifierStep {
    readonly separator: '/' | '//';
    readonly kind: string;
    readonly selector: Option.Option<{ readonly _tag: 'Index'; readonly index: number } | { readonly _tag: 'Key'; readonly key: string; readonly value: number | string }>;
}

interface Specifier {
    readonly path: string;
    readonly root: boolean;
    readonly steps: readonly SpecifierStep[];
    readonly end: Option.Option<readonly SpecifierStep[]>;
}

const owning =
    <A>(member: keyof A & string) =>
    <T>(value: T): value is T & A =>
        Predicate.hasProperty(value, 'toSpecifier') && Predicate.hasProperty(value, member);
const isDomObject = owning<InDesignDOMObject<unknown>>('toSpecifier');

const idStepKind = (steps: readonly SpecifierStep[], end: Option.Option<readonly SpecifierStep[]>): Option.Option<string> =>
    Option.isNone(end)
        ? Array.last(steps).pipe(
              Option.filter(({ selector }) => Option.exists(selector, (step) => step._tag === 'Key' && step.key === 'id')),
              Option.map(Struct.get('kind')),
          )
        : Option.none();

const resolve = Effect.fn('InDesign.resolve')(function* (specifier: Specifier, parseSpecifier: (path: string) => Option.Option<Specifier>) {
    const { app, ScriptLanguage } = yield* InDesign;
    const readKind = (path: string) => Option.flatMap(parseSpecifier(path), ({ steps, end }) => idStepKind(steps, end));
    const resolvePath = (path: string): Option.Option<InDesignDOMObject<unknown> | readonly InDesignDOMObject<unknown>[]> => {
        const requested = readKind(path);
        const valid = (each: unknown): each is InDesignDOMObject<unknown> => isDomObject(each) && each.isValid && (Option.isNone(requested) || Equal.equals(readKind(each.toSpecifier()), requested));
        return Option.filter(
            Option.liftThrowable((): unknown => app.doScript('resolve(arguments[0])', ScriptLanguage.JAVASCRIPT, [path]))(),
            (found): found is InDesignDOMObject<unknown> | readonly InDesignDOMObject<unknown>[] => (Array.isArray(found) ? found.every(valid) : valid(found)),
        );
    };
    const hasSelector = Array.last(specifier.steps).pipe(Option.exists(({ selector }) => Option.isSome(selector)));
    return yield* Option.match(resolvePath(specifier.path), {
        onSome: (found) => Effect.succeed(specifier.root || hasSelector ? found : Array.ensure(found)),
        onNone: () => Effect.fail(HostError.refused(`resolve ${specifier.path}`)()),
    });
});
```

`InDesign` wraps `adobe:indesign`, and `parseSpecifier` parses specifier strings (`/<kind>[@id=<n>]`, `[<n>]`, `[@name="<name>"]`, or `(<A> to <B>)` ranges) into `Specifier`. Reading native getters (`constructorName`, `length`) with a class prototype as receiver crashes InDesign; `owning` checks prototype membership via `Predicate.hasProperty` without invoking getters (`toSpecifier` for DOM objects, `everyItem` for collections, `documentOffset` for `Page`, `spreadHidden` for `Spread`, `itemLayer` for `PageItem`). `getElements()` returns concrete classes and throws on invalid specifiers. Empty collections resolve as `undefined`; `everyItem().getElements()` on a known collection returns `[]`.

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
- ExtendScript `resolve` on `[@id=<n>]` returns any object matching that id regardless of class named in that step
- Text specifiers are character spans shifting after earlier edits; `parentPage` reads `null` on pasteboard
- Parents discriminate by `constructorName` (`Character` for anchored items, `Spread` or `MasterSpread` for top-level items)
- ExtendScript invoked via `doScript` keeps its own `scriptPreferences`
- `app.selection` throws when `app.windows.length` reads 0 (windowless documents included)

## [03]-[FIELDS]

Enumerators are objects: `===` between reads of one member is false, `JSON.stringify` yields `{}`, and `String` yields the member name. Each `Enumeration` exposes upper snake, camel, and lowercase keys (`CENTER_ALIGN`, `centerAlign`, `centeralign`). Decode `{type, member}` to an enumerator and `{specifier}` to its resolved object; compare enumerators with `equals` (`Justification.CENTER_ALIGN.equals(value)`).

Refusals throw one field at a time with expected type (`"Expected Unit or Leading enumerator"`). Assign each decoded value once, recursing field by field into DOM preference objects. `JSON.stringify` replacers write enumerators by name, collections as type/specifier/length, and DOM objects as type/specifier/name/`valid`.

- `indesign-uxp-types` documents field ranges as `(Range: <min> to <max>)` and collection element classes as `@collection <class>`
- Distinct enumerator aliases decoding to one value (`FARSI_DIGITS`, `FULL_FARSI_DIGITS`) retain held members matching under `Equal.equals`
- Create members with `add()` and required arguments, then assign fields; `.properties` silently drops refused keys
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

`runInUndoStep` runs directly inside UXP scripts and nested transaction steps (top-level plugin callbacks enter through an ExtendScript `doScript` wrapper before invoking UXP). It suppresses interaction dialogs, runs a synchronous Effect under `ENTIRE_SCRIPT`, rethrows failures to trigger host rollback while preserving typed `Exit`, and closes documents opened during rolled-back steps:

```ts
const runInUndoStep = Effect.fn('InDesign.runInUndoStep')(function* <A, E, R>(label: string, body: Effect.Effect<A, E, R>) {
    const { app, SaveOptions, ScriptLanguage, UndoModes, UserInteractionLevels } = yield* InDesign;
    const services = yield* Effect.context<R>();
    const opened = app.documents.everyItem().id;
    yield* preserve(app.scriptPreferences, { userInteractionLevel: UserInteractionLevels.NEVER_INTERACT });
    let outcome: Option.Option<Exit.Exit<A, E>> = Option.none();
    const step = Effect.try({
        try: () =>
            app.doScript(
                () => {
                    const exit = Effect.runSyncExitWith(services)(body);
                    outcome = Option.some(exit);
                    Exit.match(exit, {
                        onSuccess: Function.constVoid,
                        onFailure: (cause) => {
                            throw Cause.squash(cause);
                        },
                    });
                },
                ScriptLanguage.UXPSCRIPT,
                [],
                UndoModes.ENTIRE_SCRIPT,
                label,
            ),
        catch: HostError.refused(label),
    });
    const exited = yield* step.pipe(
        Effect.andThen(Effect.suspend(() => Option.match(outcome, { onSome: Effect.succeed, onNone: () => Effect.fail(HostError.refused(label)()) }))),
        Effect.catch((error) => Option.match(outcome, { onSome: Effect.succeed, onNone: () => Effect.fail(error) })),
    );
    return yield* Effect.onError(exited, () =>
        Effect.forEach(
            Array.difference(app.documents.everyItem().id, opened),
            (id) => Effect.sync(() => app.documents.itemByID(id).close(SaveOptions.NO)),
            { discard: true },
        ),
    );
}, Effect.scoped);
```

- Nested `doScript` calls act as savepoints inside their outer step, where `document.undo()` throws
- `document.undoHistory` lists step names newest first
- Decode every field before opening a step; invalid inputs open no undo step
- Throws rolling back plugin steps log `Uncaught JS Exception` at error in UXP logs; script steps log none
- Rollback restores documents and app-wide find/change and export preferences, leaving `app.scriptPreferences` and files on disk intact
- `app.modalState` reads true under Preferences dialog (plugin `doScript` drops writes silently) and ExtendScript dialogs (writes apply)

ExtendScript rolled-back reads pass arguments as data and return values through outer variables; catches around nested throws lose thrown values, and `done` separates intentional rollback from failure:

```ts
import type { InDesignDOMObject } from 'adobe:indesign';

const readBaseProperty = (target: InDesignDOMObject<unknown>, field: string) =>
    InDesign.use(({ app, ScriptLanguage }) =>
        Effect.try({
            try: (): unknown =>
                app.doScript(
                    `var target = resolve(arguments[0]), field = arguments[1], value = null, done = false;
try {
    app.doScript(function () { target.clearOverrides(); value = target[field]; done = true; throw 0; }, ScriptLanguage.JAVASCRIPT, [], UndoModes.ENTIRE_SCRIPT);
} catch (error) { if (!done) throw error; }
value`,
                    ScriptLanguage.JAVASCRIPT,
                    [target.toSpecifier(), field],
                ),
            catch: HostError.refused(`${target.toSpecifier()} ${field}`),
        }),
    );
```

- Argument lists mixing DOM objects and strings pass the object in every slot (`[app, "fullName"]` arrives as `[app, app]`); pass specifier strings
- DOM objects returned from a rolled-back step lose their specifier; return `toSpecifier()` read inside the step
- Assigning a string to `activePage` in ExtendScript crashes InDesign; assign a `Page` object

## [05]-[PREFERENCES]

`app.scriptPreferences`, export preferences, and find/change preferences persist across scripts and sessions. Find/Change scopes save settable fields reading other than `NothingEnum.NOTHING`, reset preferences to `NOTHING` on acquire and release, and restore saved fields on release.

- `MeasurementUnits.POINTS` sets every measurement field to points; `AutoEnum.AUTO_VALUE` varies per field; unit strings (`'9mm'`) parse anywhere
- Plugin commands and panels hold `enableRedraw` false, `measurementUnit` `POINTS`, and `userInteractionLevel` `NEVER_INTERACT` under one permit
- Reads altering export preferences wrap them with `preserve` without creating a document undo step
- Scripts start at `INTERACT_WITH_ALL`; uncaught throws alert under `INTERACT_WITH_ALL` and `NEVER_INTERACT`
- `NEVER_INTERACT` turns PDF font embedding refusals into silent omissions and completes `createSubsetFont` and `menuAction.invoke()` without modals

## [06]-[GEOMETRY]

`resolve` returns coordinates in a named coordinate space independent of ruler units and origin. Top-left and bottom-right outer-stroke anchors give tight axis-aligned spread boxes for rotated, grouped, anchored, and pasteboard items:

```ts
import type { Page, PageItem } from 'adobe:indesign';

class Extent extends Schema.Class<Extent, { readonly brand: unique symbol }>('Extent')(Struct.Record(['top', 'left', 'bottom', 'right'], Schema.Finite)) {
    static readonly of = Effect.fn('Extent.of')((...placed: readonly (Page | PageItem)[]) =>
        InDesign.use(({ AnchorPoint, BoundingBoxLimits, CoordinateSpaces }) =>
            Effect.try({
                try: () =>
                    Extent.make(
                        Struct.makeReducer({ top: Number.ReducerMin, left: Number.ReducerMin, bottom: Number.ReducerMax, right: Number.ReducerMax }).combineAll(
                            Array.map(
                                Array.flatMap(Array.cartesian(placed, [AnchorPoint.TOP_LEFT_ANCHOR, AnchorPoint.BOTTOM_RIGHT_ANCHOR]), ([each, anchor]): readonly (readonly [number, number])[] =>
                                    each.resolve([anchor, BoundingBoxLimits.OUTER_STROKE_BOUNDS, CoordinateSpaces.SPREAD_COORDINATES], CoordinateSpaces.SPREAD_COORDINATES),
                                ),
                                ([x, y]) => ({ top: y, left: x, bottom: y, right: x }),
                            ),
                        ),
                    ),
                catch: HostError.refused(`extent of ${Array.map(placed, (each) => each.toSpecifier()).join(', ')}`),
            }),
        ),
    );
}
```

- `page.parent.resolve([[0, 0], page.index], CoordinateSpaces.SPREAD_COORDINATES, true)` locates a page's ruler origin in spread space
- `geometricBounds` orders `[top, left, bottom, right]` in ruler units; `page.bounds` reads spread points shifted by `zeroPoint`
- Call `parentStory.recompose()` or `document.recompose()` before reading anchored item geometry
- `spread.pageItems.everyItem().getElements()` lists front to back; `page.pageItems` lists base layer first
- Read `effectivePpi` per item of `allGraphics`; bulk `everyItem().effectivePpi` returns `undefined`
- `marginPreferences.left` is inside margin on facing pages (`page.side` names which side)
- Anchor `resolve` on `Spread` includes pasteboard; compute page-only spread extents with `Extent.of` over its pages

## [07]-[EXPORT]

Export reads persistent app-wide preferences, fails silently without throwing under `NEVER_INTERACT`, and writes no file when inputs are rejected:

```ts
import type { Page, PageItem, Spread } from 'adobe:indesign';

const exportPng = Effect.fn('InDesign.exportPng')(function* (found: Page | Spread | PageItem, longestSide: number, nativePath: string, options: Record.ReadonlyRecord<string, unknown>) {
    const [indesign, { fs }] = yield* Effect.all([InDesign, HostRuntime]);
    const { app, ExportFormat, PNGExportRangeEnum, PNGColorSpaceEnum, PNGQualityEnum } = indesign;
    const isDocumentPage = (each: Page | Spread | PageItem): each is Page => indesign.page(each) && indesign.spread(each.parent);
    const { source, placed, range } = Match.value(found).pipe(
        Match.when(isDocumentPage, (each) => ({ source: each.parent.parent, placed: [each], range: { pageString: `+${each.documentOffset + 1}`, exportingSpread: false } })),
        Match.when(indesign.spread, (each) => ({ source: each.parent, placed: each.pages.everyItem().getElements(), range: { pageString: `+${each.pages.firstItem().documentOffset + 1}`, exportingSpread: true } })),
        Match.orElse((each) => ({ source: each, placed: [each], range: {} })),
    );
    const refused = HostError.refused(`PNG export of ${found.toSpecifier()}`);
    const { top, left, bottom, right } = yield* Extent.of(...placed);
    const span = yield* Effect.filterOrFail(Effect.succeed(Math.max(right - left, bottom - top)), Number.isGreaterThan(0), () => refused());
    const resolution = yield* Effect.filterOrFail(Effect.succeed((longestSide * 72) / span), Number.isGreaterThanOrEqualTo(1), () => refused());
    const defaults = {
        pngColorSpace: PNGColorSpaceEnum.RGB,
        pngQuality: PNGQualityEnum.MAXIMUM,
        transparentBackground: false,
        antiAlias: true,
        useDocumentBleeds: false,
        simulateOverprint: false,
        pngExportRange: PNGExportRangeEnum.EXPORT_RANGE,
        pngSuffix: '',
        exportingHiddenSpread: true,
        exportResolution: Math.min(resolution, 2400),
        ...range,
    };
    yield* preserve(app.pngExportPreferences, defaults, [...Struct.keys(defaults), ...Record.keys(options)]);
    yield* writeFields(app.pngExportPreferences, options);
    yield* Effect.try({ try: () => source.exportFile(ExportFormat.PNG_FORMAT, nativePath), catch: refused }).pipe(
        Effect.andThen(Effect.try({ try: () => fs.readFileSync(nativePath).byteLength, catch: refused })),
        Effect.filterOrFail(Number.isGreaterThan(0), () => refused()),
    );
}, Effect.scoped);
```

`indesign.page` and `indesign.spread` are `owning` predicates on `InDesign` (`documentOffset`, `spreadHidden`), `isDocumentPage` excludes `MasterSpread` pages, and `HostRuntime` supplies `fs`.

- `exportResolution` persists across sessions; clamp upper bounds to declared range, refuse targets below minimum, default 72 ppi (one pixel/point)
- Set `pngExportRange` and `pageString` together to prevent leftover `pageString` values from producing empty exports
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

- GREP styles can leave `appliedCharacterStyle` as `[None]` and keep one `textStyleRange` across mixed formatting; inspect `appliedNestedStyles`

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
- `findChangeGrepOptions` lacks a case flag; use inline modifiers (`(?i)`, `(?-i)`)
- Locked-layer and locked-story flags allow finding alone; hidden conditional text stays excluded
- `saveFindChangeQuery(name, SearchModes.GREP_SEARCH)` saves preferences without search scope
- Factory queries sit under `<app.filePath>/Presets/Find-Change Queries/<mode>/<$.locale>/`; user queries sit beside `scriptsFolder` parent
- `nestedGrepStyles.add({ grepExpression, appliedCharacterStyle })` attaches inheriting GREP styles to paragraph styles

## [10]-[FONTS]

`fontFamily` and `fontStyleName` provide face metadata that splitting `Font.name` can misstate; `location` holds a file path or a non-file label:

```ts
import type { Font } from 'adobe:indesign';

const readFontSource = Effect.fn('InDesign.readFontSource')(function* (face: Font, characters: string, subsetPath: string) {
    const [{ FontStatus }, { fs }] = yield* Effect.all([InDesign, HostRuntime]);
    const refused = HostError.refused(`subset of ${face.name}`);
    const readSubset = Effect.try({ try: () => face.createSubsetFont(characters, subsetPath), catch: refused }).pipe(
        Effect.andThen(Effect.try({ try: () => new Uint8Array(fs.readFileSync(subsetPath)), catch: refused })),
        Effect.filterOrFail(({ byteLength }) => byteLength > 0, () => refused()),
        Effect.asSome,
    );
    return yield* face.status.equals(FontStatus.INSTALLED)
        ? Effect.filterOrElse(readBytes(face.location), Option.isSome, () => readSubset)
        : Effect.succeedNone;
});
```

Check `status` first (`app.fonts.itemByName` returns a valid specifier for missing faces where `location` throws). When the font file is unreadable, `readSubset` recovers bytes for `characters` into a scoped temporary `subsetPath` under `NEVER_INTERACT`. `postscriptName` selects one face inside a font collection.

- `Font.checkOpenTypeFeature(<OpenTypeFeature>)` reports GSUB/GPOS features alone and omits applied `morx` features
- Variable faces expose `designAxesName` and `designAxesValues` (subsets drop axes); `designAxes*` on static faces throws (bulk reads included)
- Application fonts can repeat equal faces, and document vs application font objects for one face can compare unequal
- Point-size writes can reset `opsz`; write point size before explicit optical-size coordinates

## [11]-[PREFLIGHT]

`document.activeProcess` holds one live preflight process per document:
- `activeProcess` throws `"Preflighting is turned off for this document."` while `preflightOff` is true
- InDesign's idle task finishes `activeProcess` only while InDesign is the active application (regardless of App Nap), with no completion event
- `aggregatedResults` throws `"Aggregated Result for this process is not available."` while running, else returns `[name, profile, rows]`
- Rows hold `[depth, label, page, info, [key, value][]]` (1 category, 2 rule with count, 3 issue kind) and omit specifiers; empty rows mean no issues
- Resolve profiles over `app.preflightProfiles.everyItem().getElements()` (`itemByName('[Basic]')` reads invalid)
- `preflightWorkingProfile` writes update the live process at once
- `app.preflightProcesses.add(document, profile)` ignores document options and completes via `waitForProcess()` while InDesign is inactive
- `waitForProcess()` disables and re-enables preflight globally and returns `false` on completion
- `activeProcess.waitForProcess()` returns `false` immediately without waiting
- `preflightEmbedWorkingProfile` reads on `app` alone (document `preflightOptions` throws)

## [12]-[SCRIPTS]

UXP scripts answer once through `script.setResult` and fire no timers:
- Clients discover installs via Launch Services for `.idjs` URLs and dispatch `do script` in `uxpscript`
- Runners switch to async mode when source contains `async ` or `await ` (strings and comments included) and reply empty; required modules escape
- `.idjs` files invoked by URL run sibling `require('./main.js')` bundles synchronously
- Large inline text runs nothing; load bundles via `new Function('require', readFileSync(path, { encoding: 'utf-8' }))(require)`
- `fullName`, `filePath`, `File` getters, and `getTemporaryFolder()` return promises in UXP
- ExtendScript `resolve(<specifier>)[<field>].fsName` and `Folder.temp.fsName` read paths synchronously
- Script listeners survive script exit (reading `handler` or `properties` crashes InDesign); post-return DOM continuations crash InDesign

## [13]-[PLUGINS]

InDesign runs `main` of every enabled plugin at startup regardless of panel visibility, and timers continue running while hidden:
- `host.app` other than `ID` rejects loading; panels register Window menu actions where commands and shortcuts bind none
- Floating panel tabs display `label` alone
- `adobe:indesign` re-exports `InDesignEventMap`; `Application` and `ToolBox` expose typed `AFTER_*` constants (`afterSelectionChanged`)
- `addEventListener` checks `<type>` against target `events`, fails 30625 with `captures: true`, and exposes no `withProperties` parameter
- Removing another context's listener exposes only `id` and `eventType`; unload holds `PluginRuntime::destroy`, deadlocking DOM calls or releases
- Register named listeners via `target.eventListeners.add(type, handler, false, { name })`, removing valid `itemByName(name)` first, with no release
- Panel menu toggles invoke neither `show` nor `hide`; hidden panel listeners keep executing
- Reading `enabled` or `checked` on Character panel actions 26996 to 27015 crashes InDesign (bulk reads included)
- Once user `ID.json` exists, InDesign loads only its rows (absolute `path` rows load nothing)
- Run `UnifiedPluginInstallerAgent --remove` only while InDesign is quit

Session-scoped loading from a script:
1. Call `pluginManager.createPlugin(folder, pluginManager.PLUGIN_TYPE_THIRD_PARTY_V2)`
2. Call `pluginManager.addPlugin(plugin, true)` (`2` indicates success)
3. Call `plugin.showPanel(<panel id>)` inside a `.then` callback to start its runtime after the script returns
4. Restart InDesign to load rebuilt code for that id; avoid `plugin.runtime.load()` or `disablePlugin` during active DOM calls
