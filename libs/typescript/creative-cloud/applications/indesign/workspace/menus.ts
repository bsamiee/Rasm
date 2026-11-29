import { InterfaceDescription, type Source } from '@rasm/macos-automation/interface-description';
import { HostError } from '@rasm/object-model/host-object';
import { Specifier } from '@rasm/object-model/specifier';
import { Unmatched } from '@rasm/search/unmatched';
import type { Panel } from 'adobe:indesign';
import { Array, Cause, Effect, Formatter, Match, Option, Predicate, pipe, Result, Schema } from 'effect';
import { InDesign } from '#/scripting/application';
import { unavailable, write } from '#/scripting/properties';
import { locate } from '#/scripting/specifiers';

// --- [OPERATIONS] ----------------------------------------------------------------------

const same = Schema.toEquivalence(InterfaceDescription.Locator);
const roots = InDesign.useSync(({ app }): readonly [typeof InterfaceDescription.Locator.Type, typeof InterfaceDescription.Locator.Type] => [[[app.menuActions.constructorName, app.constructorName]], [[app.panels.constructorName, app.constructorName]]]);
const describe = Effect.fn('describe')(function* ({ within }: Parameters<Source['describe']>[0]) {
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
                                    role: constructorName,
                                    label: { text: name },
                                    value: { _tag: 'bool', value: visible },
                                })),
                            ),
                        },
                        {
                            locator: menuRoot,
                            kind: 'menuBar',
                            controls: Array.map(Array.dedupe(menuActions.everyItem().area), (area): InterfaceDescription['containers'][number]['controls'][number] => ({ locator: areaAt(area), kind: 'item', role: menuActions.constructorName, label: { text: area }, opens: levelAt(area) })),
                        },
                    ],
                }),
            catch: HostError.refused('panels and menu areas'),
        });
    }
    const [, area] = Array.lastNonEmpty(within);
    yield* same(within, areaAt(area)) ? Effect.void : Unmatched.of({ subject: 'menu area', query: Option.some(area), candidates: Array.dedupe(menuActions.everyItem().area) });
    return yield* Effect.try({
        try: () => {
            const { area: areas, id: ids } = menuActions.everyItem();
            return InterfaceDescription.make({
                containers: [
                    {
                        locator: levelAt(area),
                        kind: 'menu',
                        title: area,
                        parent: menuRoot,
                        controls: Array.map(
                            Array.filterMap(Array.zip(areas, ids), ([named, id]) => (named === area ? Result.succeed(menuActions.itemByID(id)) : Result.failVoid)),
                            (action): InterfaceDescription['containers'][number]['controls'][number] => ({
                                locator: Array.append(areaAt(area), [action.constructorName, action.toSpecifier()] as const),
                                kind: 'item',
                                role: action.constructorName,
                                label: { text: action.name },
                                ...(Option.isSome(unavailable(action, 'enabled', false)) ? {} : { enabled: action.enabled, ...(action.checked ? { mark: '✓' } : {}) }),
                            }),
                        ),
                    },
                ],
            });
        },
        catch: HostError.refused(area),
    });
});
const operate = Effect.fn('operate')(function* (payload: Parameters<Source['operate']>[0]) {
    const { app, owning } = yield* InDesign;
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
                Effect.flatMap((panel) => Effect.flatten(write(panel, { visible: Predicate.isBoolean(to) ? to : !panel.visible } satisfies Partial<Panel>))),
            ),
        ),
        Match.when([menuActions.constructorName, Match.string, Match.string], (identifiers) =>
            Schema.decodeEffect(Specifier.FromString)(Array.lastNonEmpty(identifiers)).pipe(
                Effect.flatMap(locate),
                Effect.filterOrFail(owning('invoke'), () => Unmatched.of({ subject: 'menu action', query: Option.some(Array.lastNonEmpty(identifiers)) })),
                Effect.filterOrFail(
                    (action) => to === undefined || (Predicate.isBoolean(to) && Option.isNone(unavailable(action, 'checked', false))),
                    () => new Cause.IllegalArgumentError(`${text} invokes with no value, or takes the boolean its checked state turns to`),
                ),
                Effect.flatMap((action) => (to === undefined || to !== action.checked ? Effect.try({ try: action.invoke.bind(action), catch: refused }) : Effect.void)),
            ),
        ),
        Match.orElse(() => Unmatched.of({ subject: 'control of the workspace', query: Option.some(text) })),
    );
});
const workspace = { roots, describe, operate };

// --- [EXPORTS] -------------------------------------------------------------------------

export { workspace };
