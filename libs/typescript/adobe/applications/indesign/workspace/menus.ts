import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { HostError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { Unmatched } from '@rasm/search/errors';
import type { Panel } from 'adobe:indesign';
import { Array, Cause, Effect, Equal, Formatter, Match, Option, Predicate, pipe, Result, Schema } from 'effect';
import { InDesign } from '#/scripting/application';
import { Properties } from '#/scripting/properties';

// --- [OPERATIONS] ----------------------------------------------------------------------

const roots = InDesign.useSync(({ app }): readonly [typeof InterfaceDescription.Locator.Type, typeof InterfaceDescription.Locator.Type] => [[[app.menuActions.constructorName, app.constructorName]], [[app.panels.constructorName, app.constructorName]]]);
const describe = Effect.fn('describe')(function* ({ within }: Parameters<Parameters<typeof InterfaceDescription.serve>[0]['describe']>[0]) {
    const [{ app }, [menuRoot, panelRoot]] = yield* Effect.all([InDesign, roots]);
    const { panels, menuActions } = app;
    const areaAt = (named: string) => Array.append(menuRoot, [menuActions.constructorName, named] as const);
    const levelAt = (named: string) => Array.append(areaAt(named), ['menu' satisfies InterfaceDescription['containers'][number]['kind'], named] as const);
    if (within === undefined) {
        return yield* Effect.try({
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
            catch: HostError.refused('panels and menu areas'),
        });
    }
    const [, area] = Array.lastNonEmpty(within);
    yield* Option.liftPredicate(area, (named) => !Equal.equals(within, areaAt(named))).pipe(
        Option.map((named) => Unmatched.of({ subject: 'menu area', query: Option.some(named), candidates: Array.dedupe(menuActions.everyItem().area) })),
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
                                ...(Option.isSome(Properties.unavailable(action, 'enabled', false)) ? {} : { enabled: action.enabled, ...(action.checked ? { mark: '✓' } : {}) }),
                            }),
                        ),
                    },
                ],
            });
        },
        catch: HostError.refused(area),
    });
});
const operate = Effect.fn('operate')(function* (payload: Parameters<Parameters<typeof InterfaceDescription.serve>[0]['operate']>[0]) {
    const { app } = yield* InDesign;
    const { panels, menuActions } = app;
    const text = Formatter.format(payload.locator);
    const refused = HostError.refused(text);
    const { locator, to } = yield* Match.valueTags(payload, {
        press: (press) => Effect.succeed(press),
        pointer: () => Unmatched.of({ subject: 'canvas of the workspace', query: Option.some(text) }),
    });
    yield* Match.value([Array.headNonEmpty(locator)[0], ...Array.map(Array.tailNonEmpty(locator), ([, identifier]) => identifier)]).pipe(
        Match.when([panels.constructorName, Match.string], ([, name]) =>
            Effect.try({ try: () => panels.itemByName(name), catch: refused }).pipe(
                Effect.filterOrFail(
                    ({ isValid }) => isValid,
                    () => Unmatched.of({ subject: 'panel', query: Option.some(name) }),
                ),
                Effect.flatMap((panel) => Effect.flatten(Properties.write(panel, { visible: Predicate.isBoolean(to) ? to : !panel.visible } satisfies Partial<Panel>))),
            ),
        ),
        Match.when([menuActions.constructorName, Match.string, Match.string], (identifiers) =>
            Schema.decodeEffect(Specifier.FromString)(Array.lastNonEmpty(identifiers)).pipe(
                Effect.flatMap(InDesign.locate),
                Effect.filterOrFail(InDesign.owning('invoke'), () => Unmatched.of({ subject: 'menu action', query: Option.some(Array.lastNonEmpty(identifiers)) })),
                Effect.filterOrFail(
                    (action) => to === undefined || (Predicate.isBoolean(to) && Option.isNone(Properties.unavailable(action, 'checked', false))),
                    () => new Cause.IllegalArgumentError(`${text} takes no value, or a boolean where its action holds a checked state`),
                ),
                Effect.flatMap((action) => Effect.when(Effect.try({ try: action.invoke.bind(action), catch: refused }), Effect.succeed(to === undefined || to !== action.checked))),
            ),
        ),
        Match.orElse(() => Unmatched.of({ subject: 'control of the workspace', query: Option.some(text) })),
    );
});
const workspace = { roots, describe, operate };

// --- [EXPORTS] -------------------------------------------------------------------------

export { workspace };
