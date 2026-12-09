import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { Array, DateTime, Equal, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { describe, expect, it } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type ControlEntry = readonly [string, (typeof Element.Observation.Encoded)['controls'][string]];

// --- [CONSTANTS] -----------------------------------------------------------------------

const OWNER = { username: 'owner', homedir: '/Users/owner' } as const;
const CONTAINER = '["AXDialog","Export"]';
const START = Temporal.Instant.from('2026-11-25T09:00:00Z').epochMilliseconds;
const STATIC_FIELDS = Struct.keys(Struct.omit(Element.ControlDescriptor.fields, ['label', 'options', 'opens']));
const ALIKE_FIELDS = ['parent', 'role', 'kind', 'help'] as const;
const CONTROL_COUNT = 120;
const POSITIONAL_COUNT = 40;
const decodeObservation = Schema.decodeSync(Element.Observation);
const INITIAL_CONTROLS = Record.fromEntries(Array.makeBy(CONTROL_COUNT, (index): ControlEntry => [`["AXButton","item-${index}"]`, { kind: 'action', role: 'AXButton', label: { text: `Item ${index}` }, positional: index % 4 === 0, help: `Action ${index}` }]));
const INITIAL_LAYOUT = Record.fromEntries(
    Array.makeBy(CONTROL_COUNT / 4, (index) => [
        `["AXButton","item-${index * 4}"]`,
        [
            [24, 32 + index * 28],
            [120, 22],
        ] as const,
    ]),
);
const INITIAL_READ = decodeObservation({
    build: '22.1.0.19',
    container: CONTAINER,
    kind: 'dialog',
    title: 'Export',
    modal: true,
    layer: 8,
    size: [720, 560],
    opened: DateTime.formatIso(DateTime.makeUnsafe(START)),
    at: DateTime.formatIso(DateTime.makeUnsafe(START)),
    truncated: false,
    documents: [],
    conditions: [
        { _tag: 'value', at: '["AXPopUpButton","preset"]', value: 'Print' },
        { _tag: 'documents', held: true },
        { _tag: 'modal', at: CONTAINER },
    ],
    controls: INITIAL_CONTROLS,
    layout: INITIAL_LAYOUT,
    values: { '["AXPopUpButton","preset"]': 'Print' },
});
const FOLLOWUP_CONTROLS = Record.fromEntries(Array.makeBy(CONTROL_COUNT / 2, (index): ControlEntry => [`["AXButton","item-${index}"]`, { kind: 'action', role: 'AXButton', label: { text: `Item ${index}` }, positional: index % 4 === 0, help: index % 3 === 0 ? `Updated ${index}` : `Action ${index}` }]));
const FOLLOWUP_READ = decodeObservation({
    build: '22.1.0.19',
    container: CONTAINER,
    kind: 'dialog',
    title: 'Export',
    modal: true,
    layer: 8,
    size: [720, 560],
    opened: DateTime.formatIso(DateTime.makeUnsafe(START + 60_000)),
    at: DateTime.formatIso(DateTime.makeUnsafe(START + 60_000)),
    truncated: false,
    documents: [],
    conditions: [
        { _tag: 'value', at: '["AXPopUpButton","preset"]', value: 'Web' },
        { _tag: 'documents', held: true },
        { _tag: 'modal', at: CONTAINER },
    ],
    controls: FOLLOWUP_CONTROLS,
    layout: INITIAL_LAYOUT,
    values: { '["AXPopUpButton","preset"]': 'Web' },
});
const [, SEEDED_MAP] = InterfaceMap.empty.observe(INITIAL_READ, OWNER);
const POSITIONAL_SEED_READ = decodeObservation({
    build: '22.1.0.19',
    container: CONTAINER,
    kind: 'dialog',
    title: 'Export',
    modal: true,
    layer: 8,
    size: [720, 560],
    opened: DateTime.formatIso(DateTime.makeUnsafe(START)),
    at: DateTime.formatIso(DateTime.makeUnsafe(START)),
    truncated: false,
    documents: [],
    conditions: [],
    controls: Record.fromEntries(Array.makeBy(POSITIONAL_COUNT, (index): ControlEntry => [`["AXButton","pos-${index}"]`, { kind: 'action', role: 'AXButton', label: { text: `Pos ${index}` }, positional: true, help: `Field ${index}` }])),
    layout: Record.fromEntries(
        Array.makeBy(POSITIONAL_COUNT, (index) => [
            `["AXButton","pos-${index}"]`,
            [
                [24, 32 + index * 28],
                [120, 22],
            ] as const,
        ]),
    ),
    values: {},
});
const [, POSITIONAL_MAP] = InterfaceMap.empty.observe(POSITIONAL_SEED_READ, OWNER);
const SHIFTED_READ = decodeObservation({
    build: '22.2.0.0',
    container: CONTAINER,
    kind: 'dialog',
    title: 'Export',
    modal: true,
    layer: 8,
    size: [720, 560],
    opened: DateTime.formatIso(DateTime.makeUnsafe(START + 120_000)),
    at: DateTime.formatIso(DateTime.makeUnsafe(START + 120_000)),
    truncated: false,
    documents: [],
    conditions: [],
    controls: Record.fromEntries(Array.makeBy(POSITIONAL_COUNT, (index): ControlEntry => [`["AXButton","shifted-${index}"]`, { kind: 'action', role: 'AXButton', label: { text: `Pos ${index}` }, positional: true, help: `Field ${index}` }])),
    layout: Record.fromEntries(
        Array.makeBy(POSITIONAL_COUNT, (index) => [
            `["AXButton","shifted-${index}"]`,
            [
                [26, 33 + index * 28],
                [120, 22],
            ] as const,
        ]),
    ),
    values: {},
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/macos-automation hot paths', () => {
    it('observes re-read containers faster than unhoisted schema checks, Struct.pick diffs, and difference/intersection', async ({ bench }) => {
        const storedEntry = SEEDED_MAP.containers[CONTAINER];
        const conditionSubject = Element.Condition.matchOrElse({ value: ({ _tag, at }) => ({ _tag, at }) }, ({ _tag }) => ({ _tag }));
        const result = await bench.compare(
            bench('InterfaceMap.observe (indexed conditions + direct static check)', () => SEEDED_MAP.observe(FOLLOWUP_READ, OWNER)),
            bench('InterfaceMap.observe (Struct.pick + difference/intersection baseline)', () => {
                const remembered = Schema.is(Element.Observation.fields.kind.pick(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt', 'menuBar', 'statusItem', 'menu']))(FOLLOWUP_READ.kind);
                const changed = Record.filterMap(FOLLOWUP_READ.controls, (shape, locator) => {
                    const before = storedEntry?.controls[locator];
                    return before !== undefined && Equal.equals(Struct.pick(before, STATIC_FIELDS), Struct.pick(shape, STATIC_FIELDS)) ? Result.failVoid : Result.succeed(locator);
                });
                const prior = storedEntry?.container.scopes[0]?.atoms ?? [];
                const missed = Record.map(storedEntry?.controls ?? {}, () => Array.isReadonlyArrayNonEmpty(Array.intersection(Array.difference(FOLLOWUP_READ.conditions, prior).map(conditionSubject), prior.map(conditionSubject))));
                return [remembered, changed, missed] as const;
            }),
            { iterations: 20, warmupIterations: 3 },
        );
        expect(result.get('InterfaceMap.observe (indexed conditions + direct static check)')).toBeFasterThan(result.get('InterfaceMap.observe (Struct.pick + difference/intersection baseline)'));
    });

    it('pairs overlapping shifted positional controls faster than Struct.pick/Option.all/Math.hypot baseline', async ({ bench }) => {
        const storedControls = POSITIONAL_MAP.containers[CONTAINER]?.controls ?? {};
        const incoming = Record.toEntries(SHIFTED_READ.controls).map(([locator, shape]) => [locator, { ...shape, frame: Record.get(SHIFTED_READ.layout, locator) }] as const);
        const candidates = Record.toEntries(storedControls);
        const result = await bench.compare(
            bench('InterfaceMap.observe (single-pass positional pairing)', () => POSITIONAL_MAP.observe(SHIFTED_READ, OWNER)),
            bench('InterfaceMap.observe (filter/flatMap/Math.hypot positional baseline)', () =>
                Array.mapAccum(incoming, candidates, (left, [locator, shape]) => {
                    const overlapping = left
                        .filter(([, control]) => Equal.equals(Struct.pick(control, ALIKE_FIELDS), Struct.pick(shape, ALIKE_FIELDS)))
                        .flatMap(([at, control]) => Option.toArray(Option.all({ from: control.frame, to: shape.frame })).map((frames) => ({ at, ...frames })))
                        .filter(({ from: [[x1, y1], [w1, h1]], to: [[x2, y2], [w2, h2]] }) => x1 < x2 + w2 && x2 < x1 + w1 && y1 < y2 + h2 && y2 < y1 + h1);
                    const nearest = Option.liftPredicate(overlapping, Array.isArrayNonEmpty).pipe(Option.map(Array.min(Order.mapInput(Order.Number, ({ from: [[x1, y1]], to: [[x2, y2]] }: (typeof overlapping)[number]) => Math.hypot(x1 - x2, y1 - y2)))));
                    return Option.match(nearest, { onNone: () => [left, Option.none()] as const, onSome: ({ at }) => [left.filter(([remaining]) => remaining !== at), Option.some([locator, at] as const)] as const });
                })),
            { iterations: 20, warmupIterations: 3 },
        );
        expect(result.get('InterfaceMap.observe (single-pass positional pairing)')).toBeFasterThan(result.get('InterfaceMap.observe (filter/flatMap/Math.hypot positional baseline)'));
    });
});
