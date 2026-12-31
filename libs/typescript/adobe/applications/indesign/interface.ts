import { ShortcutNotation } from '@rasm/adobe-installation/shortcut-notation';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import type { Panel } from 'adobe:indesign';
import { Array, Effect, Equal, FileSystem, flow, Formatter, Match, Option, Path, pipe, Predicate, Result, Schema, SchemaGetter, Stream, String, Struct, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';
import { type DefaultTreeAdapterMap, defaultTreeAdapter, html, parseFragment } from 'parse5';
import { InDesign } from '#/application';
import { InDesignObject } from '#/object';

// --- [OPERATIONS] ----------------------------------------------------------------------

const roots = InDesign.useSync(({ app }): readonly [typeof InterfaceDescription.LocatorPath.Type, typeof InterfaceDescription.LocatorPath.Type] => [[[app.menuActions.constructorName, app.constructorName]], [[app.panels.constructorName, app.constructorName]]]);

const readText = (node: DefaultTreeAdapterMap['childNode']): string =>
    Option.match(Option.liftPredicate(node, defaultTreeAdapter.isElementNode), { onNone: () => (defaultTreeAdapter.isTextNode(node) ? node.value : ''), onSome: ({ tagName, childNodes }) => (html.getTagID(tagName) === html.TAG_ID.BR ? '\n' : childNodes.map(readText).join('')) });

const decodeFolders = Schema.decodeUnknownEffect(Schema.Tuple([Schema.String, Schema.String, Schema.String]));
const decodeActionId = Schema.decodeUnknownOption(Schema.TemplateLiteralParser([Schema.FiniteFromString, ' + ', Schema.FiniteFromString]).pipe(Schema.decodeTo(Schema.Int, { decode: SchemaGetter.transform(([area, , offset]: readonly [number, ' + ', number]) => area + offset), encode: SchemaGetter.forbiddenEncoding })));
const decodeShortcut = Schema.decodeOption(ShortcutNotation);

const activeShortcuts = Effect.gen(function* () {
    const [{ app, ScriptLanguage }, files, path] = yield* Effect.all([InDesign, FileSystem.FileSystem, Path.Path]);
    const refusal = ObjectModelError.refused('active shortcut set');
    const set = yield* Effect.try({ try: () => `${app.generalPreferences.keyboardShortcutSet}.indk`, catch: refusal });
    const located = Effect.try({ try: (): unknown => app.doScript('[app.scriptPreferences.scriptsFolder.parent.parent.fsName, app.filePath.fsName + "/Presets", $.locale]', ScriptLanguage.JAVASCRIPT), catch: refusal });
    const [settings, presets, locale] = yield* Effect.flatMap(located, (folders) => decodeFolders(folders));
    const presetFile = path.join(presets, 'InDesign Shortcut Sets', locale, set);
    const text = yield* files.readFileString((yield* files.exists(presetFile)) ? presetFile : path.join(settings, 'InDesign Shortcut Sets', set));
    const rows = Xml.children(yield* Effect.fromResult(Xml.parse(text, { maxElementSize: globalThis.Number.POSITIVE_INFINITY })), 'shortcut').filter((row) => Xml.children(row, 'context').some((context) => Xml.text(context) === 'DefaultContext'));
    const bindings = Array.getSomes(Array.map(rows, (row) => Option.all([Option.flatMap(Array.head(Xml.children(row, 'action-id')), ({ attributes }) => decodeActionId(attributes['value'])), Option.flatMap(Array.head(Xml.children(row, 'string')), flow(Xml.text, decodeShortcut))])));
    return new Map(Array.reverse(bindings));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const InDesignInterface = InterfaceSource.toolbar({
    activeTool: Effect.map(InDesign.activeTool, ({ hint, ...tool }) => {
        const help = String.trim(
            parseFragment(hint)
                .childNodes.map(readText)
                .join('')
                .split('\n')
                .map((line) => line.replaceAll(/\s+/gv, ' ').trim())
                .join('\n'),
        );
        return { ...tool, ...(String.isNonEmpty(help) && { help }) };
    }),
    tools: InDesign.tools,
    selectTool: InDesign.selectTool,
    changes: InDesign.useSync(({ app, Application, Document, PageItem, ToolBox }) => Stream.merge(InDesign.listen(app.toolBoxTools, [ToolBox.AFTER_ATTRIBUTE_CHANGED]), InDesign.listen(app, [Application.AFTER_CONTEXT_CHANGED, Document.AFTER_IMPORT, PageItem.AFTER_PLACE]))).pipe(Stream.unwrap),
    pointer: Effect.gen(function* () {
        const document = yield* Effect.option(InDesign.currentDocument);
        return yield* Effect.try({
            try: () => ({ holding: document.pipe(Option.map(Struct.get('placeGuns')), Option.filter(Struct.get('loaded')), Option.match({ onNone: Array.empty<string>, onSome: ({ pageItems }) => Array.map(pageItems.everyItem().getElements(), (item) => item.toSpecifier()) })) }),
            catch: ObjectModelError.refused('place gun'),
        });
    }),
}).merge(
    new InterfaceSource({
        roots,
        describe: Effect.fn('InDesignInterface.describe')(function* ({ within }: { readonly within?: typeof InterfaceDescription.LocatorPath.Type }) {
            const [{ app }, [menuRoot, panelRoot]] = yield* Effect.all([InDesign, roots]);
            const { panels, menuActions } = app;
            const areaLocator = (area: string) => Array.append(menuRoot, [menuActions.constructorName, area] as const);
            const menuLocator = (area: string) => Array.append(areaLocator(area), ['menu' satisfies InterfaceDescription['containers'][number]['kind'], area] as const);
            return yield* UndefinedOr.match(within, {
                onUndefined: () =>
                    Effect.try({
                        try: () =>
                            InterfaceDescription.make({
                                containers: [
                                    {
                                        locator: panelRoot,
                                        kind: 'panel',
                                        controls: pipe(
                                            globalThis.Array.from({ length: panels.length }, (_, index) => panels.item(index)),
                                            Array.filter(({ name }) => name.length > 0),
                                            Array.map(({ constructorName, name, visible }): InterfaceDescription['containers'][number]['controls'][number] => ({ locator: Array.append(panelRoot, [constructorName, name] as const), kind: 'toggle', label: { text: name }, value: { _tag: 'bool', value: visible } })),
                                        ),
                                    },
                                    { locator: menuRoot, kind: 'menuBar', controls: Array.map(Array.dedupe(menuActions.everyItem().area), (area): InterfaceDescription['containers'][number]['controls'][number] => ({ locator: areaLocator(area), kind: 'item', label: { text: area }, opens: menuLocator(area) })) },
                                ],
                            }),
                        catch: ObjectModelError.refused('panels and menu areas'),
                    }),
                onDefined: Effect.fnUntraced(function* (locator) {
                    const [, area] = Array.lastNonEmpty(locator);
                    yield* Option.liftPredicate(area, (name) => !Equal.equals(locator, areaLocator(name))).pipe(
                        Option.map((name) => SearchError.from({ _tag: 'Missing' }, 'menu area', { query: name, candidates: Array.dedupe(menuActions.everyItem().area) })()),
                        Effect.transposeOption,
                    );
                    const shortcuts = yield* activeShortcuts.pipe(
                        Effect.tapCause((cause) => Effect.logWarning('shortcuts of menu actions left out', cause)),
                        Effect.option,
                    );
                    return yield* Effect.try({
                        try: () => {
                            const actions = menuActions.everyItem();
                            return InterfaceDescription.make({
                                containers: [
                                    {
                                        locator: menuLocator(area),
                                        kind: 'menu',
                                        title: area,
                                        parent: menuRoot,
                                        controls: Array.map(
                                            Array.filterMap(Array.zip(actions.area, actions.id), ([actionArea, id]) => (actionArea === area ? Result.succeed(menuActions.itemByID(id)) : Result.failVoid)),
                                            (action): InterfaceDescription['containers'][number]['controls'][number] => ({
                                                locator: Array.append(areaLocator(area), [action.constructorName, action.toSpecifier()] as const),
                                                kind: 'item',
                                                label: { text: action.name },
                                                ...UndefinedOr.map(Option.getOrUndefined(shortcuts)?.get(action.id), (shortcut) => ({ shortcut })),
                                                ...(Option.isNone(new InDesignObject({ object: action }).crashReason('enabled', 'read')) && { enabled: action.enabled, ...(action.checked && { mark: '✓' }) }),
                                            }),
                                        ),
                                    },
                                ],
                            });
                        },
                        catch: ObjectModelError.refused(area),
                    });
                }),
            });
        }),
        operate: Effect.fn('InDesignInterface.operate')(function* (payload: typeof InterfaceDescription.Operation.Type) {
            const { app } = yield* InDesign;
            const { panels, menuActions } = app;
            const text = Formatter.format(payload.locator);
            const refusal = ObjectModelError.refused(text);
            const { locator, to } = yield* Match.valueTags(payload, { press: (press) => Effect.succeed(press), pointer: () => SearchError.from({ _tag: 'Missing' }, 'canvas of the interface', { query: text })() });
            yield* Match.value([Array.headNonEmpty(locator)[0], ...Array.map(Array.tailNonEmpty(locator), ([, identifier]) => identifier)]).pipe(
                Match.when([panels.constructorName, Match.string], ([, name]) =>
                    Effect.try({ try: () => panels.itemByName(name), catch: refusal }).pipe(
                        Effect.filterOrFail(
                            ({ isValid }) => isValid,
                            () => SearchError.from({ _tag: 'Missing' }, 'panel', { query: name })(),
                        ),
                        Effect.flatMap((panel) => (to === undefined || Predicate.isBoolean(to) ? new InDesignObject({ object: panel }).write({ visible: to ?? !panel.visible } satisfies Partial<Panel>) : Effect.fail(ObjectModelError.invalid(`${text} takes no value, or a boolean`)()))),
                    ),
                ),
                Match.when([menuActions.constructorName, Match.string, Match.string], (identifiers) =>
                    Specifier.parse(Array.lastNonEmpty(identifiers)).pipe(
                        Effect.flatMap(InDesign.resolve),
                        Effect.filterOrFail(InDesign.is.MenuAction, () => SearchError.from({ _tag: 'Missing' }, 'menu action', { query: Array.lastNonEmpty(identifiers) })()),
                        Effect.filterOrFail(
                            (action) => to === undefined || (Predicate.isBoolean(to) && Option.isNone(new InDesignObject({ object: action }).crashReason('checked', 'read'))),
                            () => ObjectModelError.invalid(`${text} takes no value, or a boolean where its action holds a checked state`)(),
                        ),
                        Effect.flatMap((action) => (to === undefined || to !== action.checked ? Effect.try({ try: action.invoke.bind(action), catch: refusal }) : Effect.void)),
                    ),
                ),
                Match.orElse(() => SearchError.from({ _tag: 'Missing' }, 'control of the interface', { query: text })()),
            );
        }),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignInterface };
