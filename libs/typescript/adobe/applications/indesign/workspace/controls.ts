import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import type { UxpPlugin } from '@rasm/uxp/plugin';
import type { Event, Panel } from 'adobe:indesign';
import { Array, Effect, Equal, Formatter, Match, Option, Predicate, pipe, Result, Schema, Stream, String, Struct } from 'effect';
import { type DefaultTreeAdapterMap, defaultTreeAdapter, html, parseFragment } from 'parse5';
import { events } from '#/events';
import { InDesign } from '#/scripting/application';
import { Properties } from '#/scripting/properties';

// --- [OPERATIONS] ----------------------------------------------------------------------

const roots = InDesign.useSync(({ app }): readonly [typeof InterfaceDescription.LocatorPath.Type, typeof InterfaceDescription.LocatorPath.Type] => [[[app.menuActions.constructorName, app.constructorName]], [[app.panels.constructorName, app.constructorName]]]);
const rendered = (node: DefaultTreeAdapterMap['childNode']): string =>
    Option.match(Option.liftPredicate(node, defaultTreeAdapter.isElementNode), {
        onNone: () => (defaultTreeAdapter.isTextNode(node) ? node.value : ''),
        onSome: ({ tagName, childNodes }) => (html.getTagID(tagName) === html.TAG_ID.BR ? '\n' : childNodes.map(rendered).join('')),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Controls = {
    workspace: {
        roots,
        describe: Effect.fn('describe')(function* ({ within }: Parameters<Parameters<typeof InterfaceDescription.serve>[0]['describe']>[0]) {
            const [{ app }, [menuRoot, panelRoot]] = yield* Effect.all([InDesign, roots]);
            const { panels, menuActions } = app;
            const areaAt = (named: string) => Array.append(menuRoot, [menuActions.constructorName, named] as const);
            const levelAt = (named: string) => Array.append(areaAt(named), ['menu' satisfies InterfaceDescription['containers'][number]['kind'], named] as const);
            return yield* Option.match(Option.fromUndefinedOr(within), {
                onNone: () =>
                    Effect.try({
                        try: () =>
                            InterfaceDescription.make({
                                containers: [
                                    {
                                        locator: panelRoot,
                                        kind: 'panel',
                                        controls: pipe(
                                            Array.makeBy(panels.length, (index) => Option.fromUndefinedOr(panels.item(index))),
                                            Array.getSomes,
                                            Array.filter(({ name }) => name.length > 0),
                                            Array.map(({ constructorName, name, visible }): InterfaceDescription['containers'][number]['controls'][number] => ({
                                                locator: Array.append(panelRoot, [constructorName, name] as const),
                                                kind: 'toggle',
                                                label: { text: name },
                                                value: { _tag: 'bool', value: visible },
                                            })),
                                        ),
                                    },
                                    {
                                        locator: menuRoot,
                                        kind: 'menuBar',
                                        controls: Array.map(Array.dedupe(menuActions.everyItem().area), (area): InterfaceDescription['containers'][number]['controls'][number] => ({ locator: areaAt(area), kind: 'item', label: { text: area }, opens: levelAt(area) })),
                                    },
                                ],
                            }),
                        catch: ObjectModelError.refused('panels and menu areas'),
                    }),
                onSome: Effect.fnUntraced(function* (locator) {
                    const [, area] = Array.lastNonEmpty(locator);
                    yield* Option.liftPredicate(area, (named) => !Equal.equals(locator, areaAt(named))).pipe(
                        Option.map((named) => SearchError.of({ subject: 'menu area', query: Option.some(named), candidates: Array.dedupe(menuActions.everyItem().area) })),
                        Effect.transposeOption,
                    );
                    return yield* Effect.try({
                        try: () => {
                            const every = menuActions.everyItem();
                            return InterfaceDescription.make({
                                containers: [
                                    {
                                        locator: levelAt(area),
                                        kind: 'menu',
                                        title: area,
                                        parent: menuRoot,
                                        controls: Array.map(
                                            Array.filterMap(Array.zip(every.area, every.id), ([named, id]) => (named === area ? Result.succeed(menuActions.itemByID(id)) : Result.failVoid)),
                                            (action): InterfaceDescription['containers'][number]['controls'][number] => ({
                                                locator: Array.append(areaAt(area), [action.constructorName, action.toSpecifier()] as const),
                                                kind: 'item',
                                                label: { text: action.name },
                                                ...(Option.isSome(Properties.unavailable(action, 'enabled', 'read')) ? {} : { enabled: action.enabled, ...(action.checked ? { mark: '✓' } : {}) }),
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
        operate: Effect.fn('operate')(function* (payload: typeof InterfaceDescription.Operation.Type) {
            const { app } = yield* InDesign;
            const { panels, menuActions } = app;
            const text = Formatter.format(payload.locator);
            const refused = ObjectModelError.refused(text);
            const { locator, to } = yield* Match.valueTags(payload, {
                press: (press) => Effect.succeed(press),
                pointer: () => SearchError.of({ subject: 'canvas of the workspace', query: Option.some(text) }),
            });
            yield* Match.value([Array.headNonEmpty(locator)[0], ...Array.map(Array.tailNonEmpty(locator), ([, identifier]) => identifier)]).pipe(
                Match.when([panels.constructorName, Match.string], ([, name]) =>
                    Effect.try({ try: () => panels.itemByName(name), catch: refused }).pipe(
                        Effect.filterOrFail(
                            ({ isValid }) => isValid,
                            () => SearchError.of({ subject: 'panel', query: Option.some(name) }),
                        ),
                        Effect.flatMap((panel) => Effect.flatten(Properties.write(panel, { visible: Predicate.isBoolean(to) ? to : !panel.visible } satisfies Partial<Panel>))),
                    ),
                ),
                Match.when([menuActions.constructorName, Match.string, Match.string], (identifiers) =>
                    Schema.decodeEffect(Specifier.FromString)(Array.lastNonEmpty(identifiers)).pipe(
                        Effect.flatMap(InDesign.locate),
                        Effect.filterOrFail(InDesign.owning('invoke'), () => SearchError.of({ subject: 'menu action', query: Option.some(Array.lastNonEmpty(identifiers)) })),
                        Effect.filterOrFail(
                            (action) => to === undefined || (Predicate.isBoolean(to) && Option.isNone(Properties.unavailable(action, 'checked', 'read'))),
                            () => ObjectModelError.invalid(`${text} takes no value, or a boolean where its action holds a checked state`)(),
                        ),
                        Effect.flatMap((action) => Effect.when(Effect.try({ try: action.invoke.bind(action), catch: refused }), Effect.succeed(to === undefined || to !== action.checked))),
                    ),
                ),
                Match.orElse(() => SearchError.of({ subject: 'control of the workspace', query: Option.some(text) })),
            );
        }),
    },
    toolbar: {
        current: InDesign.use(({ app: { toolBoxTools } }) =>
            Effect.try({
                try: () => {
                    const help = String.trim(
                        parseFragment(toolBoxTools.currentToolHint)
                            .childNodes.map(rendered)
                            .join('')
                            .split('\n')
                            .map((line) => line.replaceAll(/\s+/gu, ' ').trim())
                            .join('\n'),
                    );
                    return { id: toolBoxTools.currentTool.toString(), label: toolBoxTools.currentToolName, ...(String.isNonEmpty(help) ? { help } : {}) };
                },
                catch: ObjectModelError.refused('current tool'),
            }),
        ),
        listed: InDesign.useSync(({ UITools, members }) => Array.filterMap(members('UITools'), (tool) => (UITools.NONE.equals(tool) ? Result.failVoid : Result.succeed({ id: tool.toString(), label: tool.toString() })))),
        select: (id: string) => InDesign.use(({ app }) => Effect.flatten(Properties.write(app.toolBoxTools, { currentTool: id }))),
        changes: Stream.merge<Event, ObjectModelError, InDesign | UxpPlugin, Event, ObjectModelError, InDesign | UxpPlugin>(
            events(({ app, ToolBox }) => [app.toolBoxTools, [ToolBox.AFTER_ATTRIBUTE_CHANGED]]),
            events(({ app, Application, Document, PageItem }) => [app, [Application.AFTER_CONTEXT_CHANGED, Document.AFTER_IMPORT, PageItem.AFTER_PLACE]]),
        ),
        pointer: Effect.gen(function* () {
            const document = yield* Effect.option(InDesign.current);
            return yield* Effect.try({
                try: () => ({ holding: document.pipe(Option.map(Struct.get('placeGuns')), Option.filter(Struct.get('loaded')), Option.match({ onNone: Array.empty<string>, onSome: ({ pageItems }) => Array.map(pageItems.everyItem().getElements(), (item) => item.toSpecifier()) })) }),
                catch: ObjectModelError.refused('place gun'),
            });
        }),
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Controls };
