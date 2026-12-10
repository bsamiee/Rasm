import { layer } from '@effect/platform-node/NodeServices';
import { assert, expect, it } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Event } from '@rasm/macos-automation/application/event';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { Array, DateTime, Deferred, Effect, FileSystem, Layer, Option, Predicate, Record, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { SqlClient } from 'effect/sql';
import { TestConsole } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOGGLE = '["AXCheckBox","Facing Pages"]';
const MENU = '["AXMenuBarItem","Window","AXMenu"]';
const SUBMENU = '["AXMenuBarItem","Window","AXMenu","AXMenuItem","Recent","AXMenu"]';
const RECENT = '["AXMenuItem","Recent"]';
const CLOSE = '["AXMenuItem","Close"]';
const CLOSE_ALL = '["AXMenuItem","Close All"]';
const LAYOUT = '["AXWindow","Layout"]';
const NEW = '["AXMenuItem","New Document…"]';
const DIALOG = '["AXDialog","New Document"]';
const UNITS = '["AXPopUpButton","Units"]';
const WIDTH = '["AXButton","Width"]';
const START = Temporal.Instant.from('2026-11-25T09:00:00Z').epochMilliseconds;
const OWNER = { username: 'fixture', homedir: '/Users/fixture' } as const;
const BUTTON = '["AXButton","Apply"]';
const BUTTON_SHAPE = { kind: 'action', role: 'AXButton', label: { text: 'Apply' }, positional: false } as const;
const POSITIONAL = { ...BUTTON_SHAPE, positional: true } as const;
const BUNDLE = 'example.synthetic.layout';
const BUILDS = ['22.1.0.19', '22.2.0.4'] as const;
const TOOLBAR: typeof InterfaceDescription.LocatorPath.Type = [['toolbar', 'tool']];
const RECTANGLE: typeof InterfaceDescription.LocatorPath.Type = Array.append(TOOLBAR, ['tool', 'RECTANGLE_TOOL'] as const);
const PEN: typeof InterfaceDescription.LocatorPath.Type = Array.append(TOOLBAR, ['tool', 'PEN_TOOL'] as const);
const DOCUMENT = '[{"key":{"document":{"type":"example.synthetic.document"}},"role":"AXWindow"}]';

// --- [OPERATIONS] ----------------------------------------------------------------------

const instant = (minute: number) => DateTime.formatIso(DateTime.makeUnsafe(START + minute * 60_000));
const decodeObservation = Schema.decodeSync(Element.Observation);
const observation = (patch: Partial<typeof Element.Observation.Encoded>) =>
    decodeObservation({
        container: DOCUMENT,
        kind: 'window',
        build: BUILDS[0],
        opened: instant(0),
        at: instant(0),
        documents: [],
        conditions: [],
        controls: {},
        layout: {},
        values: {},
        ...patch,
    });
const observedMap = (reads: readonly (typeof Element.Observation.Type)[]) => reads.reduce((map, read) => map.observe(read, OWNER)[1], InterfaceMap.empty);
const customPointer = (tool: string, digest: string): typeof Element.Pointer.Type => ({ tool, cursor: { _tag: 'custom', digest, hotSpot: [2, 3], size: [12, 16] } });
const storageLayer = Effect.map(
    FileSystem.FileSystem.use((fs) => fs.makeTempFileScoped({ suffix: '.sqlite' })),
    (filename) => Catalog.layer(InterfaceMap.catalog, SqliteNode.layer({ filename })),
);
const newDocument = [
    observation({
        container: LAYOUT,
        kind: 'window',
        layer: 0,
        size: [1440, 900],
        conditions: [{ _tag: 'documents', held: false }, { _tag: 'modal' }],
        controls: { [NEW]: { kind: 'item', role: 'AXMenuItem', label: { text: 'New Document…' }, shortcut: { key: 'n', modifiers: ['command'] } } },
    }),
    observation({
        container: DIALOG,
        kind: 'dialog',
        title: 'New Document',
        modal: true,
        layer: 8,
        size: [720, 480],
        opened: instant(1),
        at: instant(1),
        opener: { container: LAYOUT, control: NEW },
        conditions: [
            { _tag: 'value', at: UNITS, value: 'Millimeters' },
            { _tag: 'documents', held: false },
            { _tag: 'modal', at: DIALOG },
        ],
        controls: {
            [UNITS]: { kind: 'choice', role: 'AXPopUpButton', label: { text: 'Units' }, options: ['Inches', 'Millimeters', 'Points'] },
            [WIDTH]: { kind: 'measure', role: 'AXButton', label: { text: 'Width' }, help: 'Page width', positional: true, parent: DIALOG },
        },
        layout: {
            [WIDTH]: [
                [24, 96],
                [120, 22],
            ],
        },
        values: { [UNITS]: 'Millimeters', [WIDTH]: '210 mm' },
    }),
] as const;
const toolbar = (current: string, [rectangle, pen]: readonly [{ readonly label: string; readonly shortcut?: typeof Element.Shortcut.Type; readonly help?: string }, { readonly label: string; readonly shortcut?: typeof Element.Shortcut.Type; readonly help?: string }]) =>
    InterfaceDescription.make({
        containers: [
            {
                locator: TOOLBAR,
                kind: 'toolbar',
                controls: [
                    {
                        locator: Array.append(TOOLBAR, ['choice', 'tool'] as const),
                        kind: 'choice',
                        value: { _tag: 'text', value: current },
                        options: [
                            { ...rectangle, locator: RECTANGLE },
                            { ...pen, locator: PEN },
                        ],
                    },
                ],
            },
        ],
    });
const optionFacts = ({ containers }: InterfaceDescription) => Array.flatMap(containers, ({ controls }) => Array.flatMap(controls, ({ options = [] }) => Array.map(options, (option) => Struct.omit(option, ['locator']))));
const optionLabels = (described: InterfaceDescription) => Array.map(optionFacts(described), Struct.get('label'));
const failedRoutes = (map: InterfaceMap) =>
    Record.get(map.containers, DIALOG).pipe(
        Option.flatMap(({ controls }) => Record.get(controls, UNITS)),
        Option.flatMap(({ route }) => route),
        Option.match({ onNone: (): readonly string[] => [], onSome: (route) => route.failed }),
    );
const stored = (locator: string) => Effect.flatMap(SqlClient.SqlClient, (sql) => sql`SELECT body ->> '$.container.stats.last' AS last FROM containers WHERE locator = ${locator}`);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { name: 'two unexplained misses across two openings', openings: [1, 2], retired: Option.none(), changes: [] },
    { name: 'three unexplained misses in one opening', openings: [1, 1, 1], retired: Option.none(), changes: [] },
    { name: 'three unexplained misses across two openings', openings: [1, 1, 2], retired: Option.some(BUILDS[0]), changes: [{ _tag: 'Retired', at: BUTTON }] },
])('retires only after sufficient evidence: $name', ({ openings, retired, changes }) => {
    const initial = observation({ controls: { [BUTTON]: BUTTON_SHAPE } });
    const reads = openings.map((opened, index) => observation({ opened: instant(opened), at: instant(index + 1) }));
    const states = Array.scan(reads, InterfaceMap.empty.observe(initial, OWNER), ([, map], read) => map.observe(read, OWNER));
    const [, last] = Array.lastNonEmpty(states);
    assert.deepStrictEqual(last.containers[DOCUMENT]?.controls[BUTTON]?.retired, retired);
    assert.deepStrictEqual(
        states.flatMap(([events]) => events).filter(({ _tag }) => _tag === 'Retired'),
        changes,
    );
});

it.each(['toolbar', 'web'] as const)('does not remember a %s observation', (kind) => {
    const [changes, map] = InterfaceMap.empty.observe(observation({ kind, controls: { [BUTTON]: BUTTON_SHAPE } }), OWNER);
    assert.deepStrictEqual(changes, []);
    assert.deepStrictEqual(map, InterfaceMap.empty);
});

it('does not retire a control on truncated reads, even in a new build', () => {
    const read = observation({ controls: { [BUTTON]: BUTTON_SHAPE } });
    const initial = observedMap([read]);
    const rebuilt = observation({ build: BUILDS[1], opened: instant(1), at: instant(1), truncated: true });
    const [changes, next] = initial.observe(rebuilt, OWNER);
    assert.deepStrictEqual(changes, []);
    assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[BUTTON], initial.containers[DOCUMENT]?.controls[BUTTON]);
    assert.deepStrictEqual(next.application.builds, [BUILDS[1], BUILDS[0]]);
});

it('keeps a control absent under a different condition and records that condition', () => {
    const present = [{ _tag: 'value', at: TOGGLE, value: true }] as const;
    const absent = [{ _tag: 'value', at: TOGGLE, value: false }] as const;
    const read = observation({ controls: { [BUTTON]: BUTTON_SHAPE }, conditions: present });
    const initial = observedMap([read]);
    const rebuilt = observation({ build: BUILDS[1], opened: instant(1), at: instant(1), conditions: absent });
    const [changes, next] = initial.observe(rebuilt, OWNER);
    assert.deepStrictEqual(changes, []);
    assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[BUTTON]?.presence, Option.some({ present, absent }));
    assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.none());
});

it('does not count explained misses toward retirement in the same build', () => {
    const present = [{ _tag: 'value', at: TOGGLE, value: true }] as const;
    const absent = [{ _tag: 'value', at: TOGGLE, value: false }] as const;
    const paths = [present, absent, absent, present] as const;
    const map = observedMap([observation({ conditions: present, controls: { [BUTTON]: BUTTON_SHAPE } }), ...paths.map((conditions, index) => observation({ conditions, opened: instant(index + 1), at: instant(index + 1) }))]);
    const entry = map.containers[DOCUMENT]?.controls[BUTTON];
    assert.deepStrictEqual(entry?.retired, Option.none());
    assert.strictEqual(entry?.stats.missed, 4);
    const [changes, returned] = map.observe(observation({ conditions: present, opened: instant(5), at: instant(5), controls: { [BUTTON]: BUTTON_SHAPE } }), OWNER);
    assert.deepStrictEqual(changes, []);
    assert.deepStrictEqual(returned.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.none());
    assert.strictEqual(returned.containers[DOCUMENT]?.controls[BUTTON]?.stats.persistent, false);
});

it('retires on the first complete, unexplained absence in a different build', () => {
    const initial = observedMap([observation({ controls: { [BUTTON]: BUTTON_SHAPE } })]);
    const [changes, next] = initial.observe(observation({ build: BUILDS[1], at: instant(1), opened: instant(1) }), OWNER);
    assert.deepStrictEqual(changes, [{ _tag: 'Retired', at: BUTTON }]);
    assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.some(BUILDS[1]));
});

it('marks a returning retired control persistent rather than retiring it again within that build', () => {
    const read = observation({ controls: { [BUTTON]: BUTTON_SHAPE } });
    const prior = observedMap([read, observation({ build: BUILDS[1], opened: instant(1), at: instant(1) })]);
    const [returned, persistent] = prior.observe(observation({ build: BUILDS[1], opened: instant(2), at: instant(2), controls: { [BUTTON]: BUTTON_SHAPE } }), OWNER);
    assert.deepStrictEqual(prior.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.some(BUILDS[1]));
    assert.deepStrictEqual(returned, [{ _tag: 'Appeared', at: BUTTON }]);
    assert.deepStrictEqual(persistent.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.none());
    assert.strictEqual(persistent.containers[DOCUMENT]?.controls[BUTTON]?.stats.persistent, true);
    const misses = [3, 4, 5].map((minute) => observation({ build: BUILDS[1], opened: instant(minute), at: instant(minute) }));
    const final = misses.reduce((map, missed) => map.observe(missed, OWNER)[1], persistent);
    assert.deepStrictEqual(final.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.none());
    const [retired] = final.observe(observation({ build: '23.0.0', opened: instant(6), at: instant(6) }), OWNER);
    assert.deepStrictEqual(retired, [{ _tag: 'Retired', at: BUTTON }]);
});

it('prunes retired controls after two newer builds have been observed', () => {
    const initial = observedMap([observation({ controls: { [BUTTON]: BUTTON_SHAPE } })]);
    const [, retired] = initial.observe(observation({ build: BUILDS[1], opened: instant(1), at: instant(1) }), OWNER);
    const [, oneLater] = retired.observe(observation({ build: '23.0.0', opened: instant(2), at: instant(2) }), OWNER);
    const [, twoLater] = oneLater.observe(observation({ build: '24.0.0', opened: instant(3), at: instant(3) }), OWNER);
    assert.deepStrictEqual(oneLater.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.some(BUILDS[1]));
    const entry = twoLater.containers[DOCUMENT];
    assert.isDefined(entry);
    assert.isFalse(Record.has(entry.controls, BUTTON));
});

it('preserves the recorded identity of each positional control by the nearest overlapping frame, with each old control matched once', () => {
    const initial = observedMap([
        observation({
            controls: { first: POSITIONAL },
            layout: {
                first: [
                    [10, 20],
                    [50, 40],
                ],
            },
        }),
        observation({
            opened: instant(1),
            at: instant(1),
            controls: { first: POSITIONAL, second: POSITIONAL },
            layout: {
                first: [
                    [10, 20],
                    [50, 40],
                ],
                second: [
                    [40, 20],
                    [50, 40],
                ],
            },
        }),
    ]);
    const [changes, next] = initial.observe(
        observation({
            build: BUILDS[1],
            opened: instant(2),
            at: instant(2),
            controls: { renamedSecond: POSITIONAL, renamedFirst: POSITIONAL },
            layout: {
                renamedSecond: [
                    [54, 21],
                    [50, 40],
                ],
                renamedFirst: [
                    [32, 22],
                    [50, 40],
                ],
            },
        }),
        OWNER,
    );
    const entry = next.containers[DOCUMENT];
    assert.isDefined(entry);
    const { controls } = entry;
    assert.deepStrictEqual(changes, []);
    assert.deepStrictEqual(Record.keys(controls).toSorted(), ['renamedFirst', 'renamedSecond']);
    assert.deepStrictEqual(
        controls['renamedSecond']?.frame,
        Option.some([
            [54, 21],
            [50, 40],
        ]),
    );
    assert.deepStrictEqual(
        controls['renamedFirst']?.frame,
        Option.some([
            [32, 22],
            [50, 40],
        ]),
    );
    assert.deepStrictEqual(
        Record.map(controls, (control) => Struct.pick(control.stats, ['seen', 'first', 'since', 'verified'])),
        {
            renamedFirst: { seen: 3, first: DateTime.makeUnsafe(START), since: Option.some(BUILDS[0]), verified: Option.some(BUILDS[1]) },
            renamedSecond: { seen: 2, first: DateTime.makeUnsafe(START + 60_000), since: Option.some(BUILDS[0]), verified: Option.some(BUILDS[1]) },
        },
    );
});

it.each([
    {
        name: 'non-overlapping frame',
        build: BUILDS[1],
        shape: POSITIONAL,
        layout: {
            renamed: [
                [90, 90],
                [20, 20],
            ],
        },
    },
    {
        name: 'touching edge only',
        build: BUILDS[1],
        shape: POSITIONAL,
        layout: {
            renamed: [
                [30, 10],
                [20, 20],
            ],
        },
    },
    { name: 'missing frame', build: BUILDS[1], shape: POSITIONAL, layout: {} },
    {
        name: 'different role',
        build: BUILDS[1],
        shape: { ...POSITIONAL, role: 'AXRadioButton' },
        layout: {
            renamed: [
                [11, 11],
                [20, 20],
            ],
        },
    },
    {
        name: 'different parent',
        build: BUILDS[1],
        shape: { ...POSITIONAL, parent: 'other' },
        layout: {
            renamed: [
                [11, 11],
                [20, 20],
            ],
        },
    },
    {
        name: 'different help',
        build: BUILDS[1],
        shape: { ...POSITIONAL, help: 'Other action' },
        layout: {
            renamed: [
                [11, 11],
                [20, 20],
            ],
        },
    },
    {
        name: 'different kind',
        build: BUILDS[1],
        shape: { ...POSITIONAL, kind: 'number' },
        layout: {
            renamed: [
                [11, 11],
                [20, 20],
            ],
        },
    },
    {
        name: 'non-positional control',
        build: BUILDS[1],
        shape: BUTTON_SHAPE,
        layout: {
            renamed: [
                [11, 11],
                [20, 20],
            ],
        },
    },
    {
        name: 'same-build observation',
        build: BUILDS[0],
        shape: POSITIONAL,
        layout: {
            renamed: [
                [11, 11],
                [20, 20],
            ],
        },
    },
] as const)('does not reuse a locator from a $name', ({ build, shape, layout }) => {
    const initial = observedMap([
        observation({
            controls: { old: POSITIONAL },
            layout: {
                old: [
                    [10, 10],
                    [20, 20],
                ],
            },
        }),
    ]);
    const [changes, next] = initial.observe(observation({ build, opened: instant(1), at: instant(1), controls: { renamed: shape }, layout }), OWNER);

    expect(changes).toContainEqual({ _tag: 'Appeared', at: 'renamed' });

    const renamed = next.containers[DOCUMENT]?.controls['renamed'];
    assert.isDefined(renamed);
    assert.deepStrictEqual(Struct.pick(renamed.stats, ['seen', 'first', 'since']), {
        seen: 1,
        first: DateTime.makeUnsafe(START + 60_000),
        since: Option.some(build),
    });
    const entry = next.containers[DOCUMENT];
    assert.isDefined(entry);
    assert.isTrue(Record.has(entry.controls, 'old'));
});

it.each([
    { name: 'unchanged within a build', build: BUILDS[0], options: ['Alpha', 'Beta'], expected: ['Alpha', 'Beta'] },
    { name: 'changed within a build', build: BUILDS[0], options: ['Gamma', 'Delta', 'Epsilon'], expected: { count: 3 } },
    { name: 'changed in a new build', build: BUILDS[1], options: ['Gamma', 'Delta'], expected: ['Gamma', 'Delta'] },
])('retains static options and collapses changing options: $name', ({ build, options, expected }) => {
    const initial = observedMap([observation({ controls: { [UNITS]: { kind: 'choice', role: 'AXPopUpButton', options: ['Alpha', 'Beta'] } } })]);
    const [, next] = initial.observe(observation({ build, opened: instant(1), at: instant(1), controls: { [UNITS]: { kind: 'choice', role: 'AXPopUpButton', options } } }), OWNER);
    assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[UNITS]?.options, Option.some(expected));
});

it('keeps a dynamic option list represented by its latest count in a later build', () => {
    const reads = [
        observation({ controls: { [UNITS]: { kind: 'choice', role: 'AXPopUpButton', options: ['Alpha'] } } }),
        observation({ opened: instant(1), at: instant(1), controls: { [UNITS]: { kind: 'choice', role: 'AXPopUpButton', options: ['Beta', 'Gamma'] } } }),
        observation({ build: BUILDS[1], opened: instant(2), at: instant(2), controls: { [UNITS]: { kind: 'choice', role: 'AXPopUpButton', options: ['Delta'] } } }),
    ];
    const states = Array.scan(reads, InterfaceMap.empty, (map, read) => map.observe(read, OWNER)[1]);
    assert.deepStrictEqual(
        states.slice(1).map((map) => map.containers[DOCUMENT]?.controls[UNITS]?.options),
        [Option.some(['Alpha']), Option.some({ count: 2 }), Option.some({ count: 1 })],
    );
});

it.each([
    { text: 'fixture, fixture!', expected: '<private>, <private>!' },
    { text: 'fixtures prefixture fixture2 2fixture', expected: 'fixtures prefixture fixture2 2fixture' },
    { text: 'éfixture fixture字', expected: 'éfixture fixture字' },
    { text: '𐐀fixture fixture𐐀', expected: '𐐀fixture fixture𐐀' },
    { text: 'ófixture fixturé', expected: 'ófixture fixturé' },
    { text: '(fixture)_fixture', expected: '(<private>)_<private>' },
    { text: '/Users/fixture/Notes', expected: '~/Notes' },
])('redacts synthetic user markers only at word boundaries: $text', ({ text, expected }) => {
    const read = observedMap([observation({ title: text })]);
    assert.deepStrictEqual(read.containers[DOCUMENT]?.container.title, Option.some(expected));
});

it('redacts synthetic document names, stems and paths in stored labels, help, options, values and conditions', () => {
    const read = observedMap([
        observation({
            title: 'sample.mock — Preview',
            documents: ['/tmp/synthetic/sample.mock'],
            conditions: [{ _tag: 'value', at: UNITS, value: 'sample' }],
            controls: { [UNITS]: { kind: 'choice', role: 'AXPopUpButton', label: { text: 'Open sample' }, help: 'Read /tmp/synthetic/sample.mock', options: ['sample.mock', 'samples'] } },
            values: { [UNITS]: 'sample.mock' },
        }),
    ]);
    const entry = read.containers[DOCUMENT];
    const control = entry?.controls[UNITS];
    assert.deepStrictEqual(entry?.container.title, Option.some('<private> — Preview'));
    assert.deepStrictEqual(entry?.container.scopes.map(Struct.get('atoms')), [[{ _tag: 'value', at: UNITS, value: '<private>' }]]);
    assert.deepStrictEqual(control?.label, Option.some({ text: 'Open <private>' }));
    assert.deepStrictEqual(control?.help, Option.some('Read <private>'));
    assert.deepStrictEqual(control?.options, Option.some(['<private>', 'samples']));
    assert.deepStrictEqual(control?.value, Option.some('<private>'));
});

it('counts synthetic cursor digests by tool in the current build only', () => {
    const initial = observedMap([observation({})]);
    const learned = [customPointer('draw', 'fixture-a'), customPointer('select', 'fixture-a'), customPointer('draw', 'fixture-a'), customPointer('select', 'fixture-b')].reduce((map, pointer) => map.observePointer(pointer), initial);
    assert.deepStrictEqual(learned.cursor('fixture-a'), Option.some({ draw: 2, select: 1 }));
    assert.deepStrictEqual(learned.cursor('fixture-b'), Option.some({ select: 1 }));
    const [, rebuilt] = learned.observe(observation({ build: BUILDS[1] }), OWNER);
    assert.deepStrictEqual(rebuilt.cursor('fixture-a'), Option.none());
    assert.deepStrictEqual(rebuilt.observePointer(customPointer('select', 'fixture-a')).cursor('fixture-a'), Option.some({ select: 1 }));
});

it.each([
    { name: 'no pointer', pointer: undefined },
    { name: 'a system cursor', pointer: { tool: 'draw', cursor: { _tag: 'system', name: 'arrow' } } },
    { name: 'no tool', pointer: { cursor: { _tag: 'custom', digest: 'fixture-a', hotSpot: [2, 3], size: [12, 16] } } },
    { name: 'no cursor', pointer: { tool: 'draw' } },
] as const)('does not record a cursor when given $name', ({ pointer }) => {
    const map = observedMap([observation({})]);
    assert.deepStrictEqual(map.observePointer(pointer), map);
});

it('does not record a cursor before observing a build', () => {
    assert.deepStrictEqual(InterfaceMap.empty.observePointer(customPointer('draw', 'fixture-a')), InterfaceMap.empty);
});

it('keeps menu metadata and the observed submenu link across an incomplete repeat read', () => {
    const menu = observation({
        container: MENU,
        kind: 'menu',
        controls: {
            [RECENT]: { kind: 'item', role: 'AXMenuItem', label: { text: 'Recent' } },
            [CLOSE]: { kind: 'item', role: 'AXMenuItem', label: { text: 'Close' }, separated: true },
            [CLOSE_ALL]: { kind: 'item', role: 'AXMenuItem', label: { text: 'Close All' }, alternate: CLOSE },
        },
    });
    const submenu = observation({ container: SUBMENU, kind: 'menu', opener: { container: MENU, control: RECENT } });
    const initial = observedMap([menu, submenu]);
    const [changes, next] = initial.observe(Struct.assign(menu, { at: DateTime.add(menu.at, { seconds: 15 }), truncated: true }), OWNER);
    assert.deepStrictEqual(changes, []);
    assert.deepStrictEqual(Option.map(next.menu(RECENT), Struct.get('locator')), Option.some(SUBMENU));
    assert.deepStrictEqual(next.containers[MENU]?.controls[RECENT]?.opens, Option.some(SUBMENU));
    assert.deepStrictEqual(next.containers[MENU]?.controls[RECENT]?.label, Option.some({ text: 'Recent' }));
    assert.deepStrictEqual(next.containers[MENU]?.controls[CLOSE]?.separated, Option.some(true));
    assert.deepStrictEqual(next.containers[MENU]?.controls[CLOSE_ALL]?.alternate, Option.some(CLOSE));
    assert.strictEqual(next.containers[MENU]?.container.stats.seen, 1);
});

it('learns the label a host source gives its selected option under the newest build, serves it while the source lists the option under another, and serves nothing a build before the newest learned', () => {
    const first = new InterfaceMap({ application: { builds: [BUILDS[0]], options: {}, cursors: {} }, containers: {} });
    const learned = first.learn(toolbar('Rectangle Tool', [{ label: 'Rectangle Tool' }, { label: 'PEN_TOOL' }]));
    const served = learned[1].learn(toolbar('Pen Tool', [{ label: 'RECTANGLE_TOOL' }, { label: 'Pen Tool' }]));
    const again = served[1].learn(toolbar('Pen Tool', [{ label: 'RECTANGLE_TOOL' }, { label: 'Pen Tool' }]));
    const updated = new InterfaceMap({ application: { builds: [BUILDS[1], BUILDS[0]], options: served[1].application.options, cursors: {} }, containers: {} }).learn(toolbar('SELECTION_TOOL', [{ label: 'RECTANGLE_TOOL' }, { label: 'PEN_TOOL' }]));
    assert.deepStrictEqual(
        { learned: optionLabels(learned[0]), served: optionLabels(served[0]), updated: optionLabels(updated[0]), kept: again[1] === served[1], unlearned: first.learn(toolbar('SELECTION_TOOL', [{ label: 'RECTANGLE_TOOL' }, { label: 'PEN_TOOL' }]))[1] === first },
        { learned: ['Rectangle Tool', 'PEN_TOOL'], served: ['Rectangle Tool', 'Pen Tool'], updated: ['RECTANGLE_TOOL', 'PEN_TOOL'], kept: true, unlearned: true },
    );
});

it('learns shortcut and help beside the label a host source gives its selected option, and serves all three while the source lists the option with only its id', () => {
    const pen = { label: 'Pen Tool', shortcut: { key: 'p', modifiers: [] }, help: 'Click to add an anchor point, drag to pull its direction handles' } as const;
    const learned = new InterfaceMap({ application: { builds: [BUILDS[0]], options: {}, cursors: {} }, containers: {} }).learn(toolbar('Pen Tool', [{ label: 'RECTANGLE_TOOL' }, pen]));
    const served = learned[1].learn(toolbar('RECTANGLE_TOOL', [{ label: 'RECTANGLE_TOOL' }, { label: 'PEN_TOOL' }]));
    assert.deepStrictEqual<unknown>({ learned: optionFacts(learned[0]), served: optionFacts(served[0]) }, { learned: [{ label: 'RECTANGLE_TOOL' }, pen], served: [{ label: 'RECTANGLE_TOOL' }, pen] });
});

it.effect(
    'reads back on a second start, after the catalog reconciles, every document the first start wrote',
    Effect.fnUntraced(function* () {
        const opened = yield* storageLayer;
        const written = yield* Effect.scoped(
            Effect.gen(function* () {
                const map = yield* InterfaceMap.open(BUNDLE, 'en');
                yield* Effect.forEach(newDocument, map.observe);
                return yield* map.present;
            }),
        ).pipe(Effect.provide(opened));
        const read = yield* InterfaceMap.open(BUNDLE, 'en').pipe(Effect.flatMap(Struct.get('present')), Effect.scoped, Effect.provide(Layer.fresh(opened)));
        assert.deepStrictEqual(Record.keys(written.containers).toSorted(), [DIALOG, LAYOUT].toSorted());
        assert.deepStrictEqual(read, written);
    }, Effect.provide(layer)),
);

it.effect(
    'writes each container whose remembered content changed as its change folds, leaves a re-read showing nothing new unwritten, and leaves the opener unwritten when a reopening finds its link held',
    Effect.fnUntraced(function* () {
        const opened = yield* storageLayer;
        const again = newDocument.map((read) => Struct.assign(read, { at: DateTime.add(read.at, { minutes: 1 }) }));
        const reopening = Array.drop(newDocument, 1).map((read) => Struct.assign(read, { opened: DateTime.add(read.at, { minutes: 2 }), at: DateTime.add(read.at, { minutes: 2 }) }));
        const between = yield* Effect.scoped(
            Effect.gen(function* () {
                const map = yield* InterfaceMap.open(BUNDLE, 'en');
                yield* Effect.forEach(newDocument, map.observe);
                const first = yield* Effect.all({ layout: stored(LAYOUT), dialog: stored(DIALOG) });
                yield* Effect.forEach(again, map.observe);
                const [reread, linked] = yield* Effect.all([Effect.all({ layout: stored(LAYOUT), dialog: stored(DIALOG) }), map.present]);
                yield* Effect.forEach(reopening, map.observe);
                const reopened = yield* map.present;
                return { first, reread, opener: linked.containers[LAYOUT], held: reopened.containers[LAYOUT] };
            }),
        ).pipe(Effect.provide(opened));
        const closed = yield* Effect.all({ layout: stored(LAYOUT), dialog: stored(DIALOG) }).pipe(Effect.provide(Layer.fresh(opened)));
        assert.deepStrictEqual(
            { first: between.first, reread: between.reread, closed },
            {
                first: { layout: [{ last: instant(0) }], dialog: [{ last: instant(1) }] },
                reread: { layout: [{ last: instant(0) }], dialog: [{ last: instant(1) }] },
                closed: { layout: [{ last: instant(0) }], dialog: [{ last: instant(3) }] },
            },
            'each change reaches the store as it folds, with the map open and after its close, and a re-read showing nothing new reaches none',
        );
        assert.deepStrictEqual(between.opener?.controls[NEW]?.opens, Option.some(DIALOG), 'the opener links the dialog it opened');
        assert.strictEqual(between.held, between.opener, 'a reopening whose opener already links it leaves the opener as it was');
    }, Effect.provide(layer)),
);

it.effect(
    'reads a store holding a document an earlier shape wrote as if that document were absent, and writes it in the current shape at its next sighting',
    Effect.fnUntraced(function* () {
        const opened = yield* storageLayer;
        const recalled = InterfaceMap.read(BUNDLE, 'en');
        const [written, aged] = yield* Effect.gen(function* () {
            const sql = yield* SqlClient.SqlClient;
            const map = yield* InterfaceMap.open(BUNDLE, 'en');
            yield* Effect.forEach(newDocument, map.observe);
            const fresh = yield* recalled;
            const rows = yield* sql`UPDATE containers SET body = replace(body, '"label":{"text":"Units"}', '"label":"Units"') WHERE locator = ${DIALOG} RETURNING instr(body, '"label":"Units"') > 0 AS aged`;
            return [fresh, rows] as const;
        }).pipe(Effect.provide(opened));
        const stale = yield* recalled.pipe(Effect.provide(Layer.fresh(opened)));
        const rewritten = yield* InterfaceMap.open(BUNDLE, 'en').pipe(
            Effect.flatMap(({ observe }) => observe(newDocument[1])),
            Effect.andThen(recalled),
            Effect.provide(Layer.fresh(opened)),
        );
        assert.deepStrictEqual(aged, [{ aged: 1 }], 'the dialog row holds its Units label as the earlier bare string');
        assert.deepStrictEqual(stale, new InterfaceMap({ application: written.application, containers: Record.remove(written.containers, DIALOG) }), 'the store reads as it would without the dialog row');
        assert.deepStrictEqual(
            (yield* TestConsole.logLines).filter((line) => Predicate.isObject(line) && !Error.isError(line)),
            [{ bundle: BUNDLE, language: 'en', table: 'containers', locator: DIALOG }],
            'first open before the rewrite logs one line naming the dropped row by its table and key and retires it, subsequent opens none',
        );
        assert.deepStrictEqual(rewritten.containers[DIALOG]?.controls[UNITS]?.label, Option.some({ text: 'Units' }), 'the dialog sighted again reads back with its label in the current shape');
    }, Effect.provide(layer)),
);

it.effect.each([
    { path: '$.container.scopes[0].atoms[0]', held: 0 },
    { path: '$.controls.apply.presence.present[0]', held: 1 },
    { path: '$.controls.apply.presence.absent[0]', held: 0 },
])(
    'retires an entry whose interned condition at $path is out of bounds without dropping its valid neighbor',
    Effect.fnUntraced(function* ({ path, held }) {
        const opened = yield* storageLayer;
        const present = [{ _tag: 'documents', held: true }] as const;
        const absent = [{ _tag: 'documents', held: false }] as const;
        const read = observation({ conditions: present, controls: { apply: BUTTON_SHAPE } });
        const missed = observation({ conditions: absent, at: instant(1) });
        const neighbor = observation({ container: LAYOUT });
        const persisted = yield* Effect.gen(function* () {
            const sql = yield* SqlClient.SqlClient;
            const map = yield* InterfaceMap.open(BUNDLE, 'en');
            yield* Effect.forEach([read, missed, neighbor], map.observe);
            const valid = yield* InterfaceMap.read(BUNDLE, 'en');
            const prior = yield* sql`SELECT json_array_length(body, '$.conditions') AS conditions, json_type(body, ${path}) AS atom, json_extract(body, '$.conditions[' || json_extract(body, ${path}) || '].held') AS held FROM containers WHERE locator = ${DOCUMENT}`;
            const changed = yield* sql`UPDATE containers SET body = json_set(body, ${path}, 2) WHERE locator = ${DOCUMENT} RETURNING json_extract(body, ${path}) AS atom`;
            return { valid, prior, changed };
        }).pipe(Effect.scoped, Effect.provide(opened));
        const recalled = yield* InterfaceMap.read(BUNDLE, 'en').pipe(Effect.provide(Layer.fresh(opened)));
        assert.deepStrictEqual(persisted.valid.containers[DOCUMENT]?.controls['apply']?.presence, Option.some({ present, absent }));
        assert.deepStrictEqual(persisted.prior, [{ conditions: 2, atom: 'integer', held }]);
        assert.deepStrictEqual(persisted.changed, [{ atom: 2 }]);
        assert.deepStrictEqual(Record.keys(recalled.containers), [LAYOUT]);
        assert.strictEqual(recalled.containers[LAYOUT]?.container.kind, 'window');
        assert.deepStrictEqual(
            (yield* TestConsole.logLines).filter((line) => Predicate.isObject(line) && !Error.isError(line)),
            [{ bundle: BUNDLE, language: 'en', table: 'containers', locator: DOCUMENT }],
        );
    }, Effect.provide(layer)),
);

it.effect(
    'ingests identified observations, shares the live map across instances, and isolates language and application keys',
    Effect.fnUntraced(function* () {
        const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
        const process = Schema.decodeEffect(Instance.fields.instance);
        const [firstId, secondId, frenchId, unrelatedId] = yield* Effect.all([process('101@1001'), process('102@1002'), process('103@1003'), process('104@1004')]);
        const first = { instance: firstId, identifier: BUNDLE, language: 'en' };
        const second = { ...first, instance: secondId };
        const french = { ...first, instance: frenchId, language: 'fr' };
        const unrelated = { ...first, instance: unrelatedId, identifier: 'example.synthetic.other' };
        const observed = observation({ controls: { [BUTTON]: BUTTON_SHAPE } });
        const different = observation({ container: LAYOUT, title: 'Separate language' });
        const running = yield* SubscriptionRef.make<readonly Instance[]>(
            [first, second, french, unrelated].map((watched) =>
                Instance.make({
                    ...watched,
                    url: new URL('file:///Synthetic.app'),
                    state: { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] },
                    listeningPorts: Result.succeed([]),
                }),
            ),
        );
        const installed = yield* SubscriptionRef.make<typeof Installation.Listing.Type>({ installations: [], unreadable: [] });
        const delivered = yield* Deferred.make<void>();
        const observations = Stream.make(Event.cases.observed.make({ instance: firstId, identifier: BUNDLE, language: 'en', observation: observed }), Event.cases.observed.make({ instance: firstId, language: 'en', observation: observation({ container: 'unidentified' }) })).pipe(
            Stream.onEnd(Deferred.succeed(delivered, undefined)),
        );
        const maps = InterfaceMap.layer(folder).pipe(Layer.provide(Layer.mock(AutomationClient, { running, installed, observations })));
        yield* Effect.gen(function* () {
            const store = yield* InterfaceMap.Store;
            yield* Deferred.await(delivered);
            const received = yield* store.read(BUNDLE);
            const english = received['en'];
            assert.isDefined(english);
            assert.deepStrictEqual(Record.keys(english.containers), [DOCUMENT]);
            yield* store.use(first, (map) => map.observe(Struct.assign(observed, { at: DateTime.add(observed.at, { seconds: 10 }) })));
            const shared = yield* store.use(second, Struct.get('present'));
            const isolated = yield* store.use(french, Struct.get('present'));
            const other = yield* store.use(unrelated, Struct.get('present'));
            yield* store.use(french, (map) => map.observe(different));
            const languages = yield* store.read(BUNDLE);
            assert.deepStrictEqual(Record.keys(shared.containers), [DOCUMENT]);
            assert.deepStrictEqual(shared.containers[DOCUMENT]?.controls[BUTTON]?.label, Option.some({ text: 'Apply' }));
            assert.deepStrictEqual(shared.containers[DOCUMENT]?.container.stats.last, DateTime.makeUnsafe(START + 10_000));
            assert.deepStrictEqual(isolated, InterfaceMap.empty);
            assert.deepStrictEqual(other, InterfaceMap.empty);
            assert.deepStrictEqual(
                Record.map(languages, (map) => Record.keys(map.containers)),
                { en: [DOCUMENT], fr: [LAYOUT] },
            );
        }).pipe(Effect.provide(maps));
    }, Effect.provide(layer)),
);

it('starts a write at the route that last passed read-back in this build, keeps every route that failed there, and starts over once the build changes', () => {
    const read = observedMap(newDocument);
    const at = { container: DIALOG, control: UNITS };
    const passed = read.prove({
        at,
        from: 'accessibility',
        outcome: Result.succeed({
            proof: 'change',
            route: { _tag: 'window', number: 7 },
            tried: [
                { route: 'accessibility', failure: AutomationError.of({ _tag: 'Reported', code: 'readBack' }, 'value') },
                { route: 'process', failure: AutomationError.of({ _tag: 'Reported', code: 'readBack' }, 'value') },
            ],
            popUps: [],
        }),
    });
    const failed = passed.prove({ at, from: 'window', outcome: Result.fail(AutomationError.of({ _tag: 'Reported', code: 'readBack' }, 'every route from window failed read-back')) });
    const [, dialog] = newDocument;
    const [, rebuilt] = passed.observe(Struct.assign(dialog, { build: Option.some(BUILDS[1]), opened: DateTime.add(dialog.at, { minutes: 5 }), at: DateTime.add(dialog.at, { minutes: 5 }) }), OWNER);
    assert.deepStrictEqual({ unread: read.route(at), passed: passed.route(at), failed: failed.route(at), rebuilt: rebuilt.route(at) }, { unread: Option.none(), passed: Option.some('window'), failed: Option.none(), rebuilt: Option.none() });
    assert.deepStrictEqual({ passed: failedRoutes(passed), failed: failedRoutes(failed) }, { passed: ['accessibility', 'process'], failed: ['accessibility', 'process', 'window', 'focused', 'system'] });
    assert.strictEqual(passed.prove({ at: { container: DIALOG, control: '["AXButton","Missing"]' }, from: 'accessibility', outcome: Result.fail(AutomationError.of({ _tag: 'Absent' }, 'gone')) }), passed, 'proof for a control the map never read leaves the map as it was');
});

it('learns no route from a step whose Accessibility call went unanswered, whose instance exited, or whose state was unchanged', () => {
    const read = observedMap(newDocument);
    const at = { container: DIALOG, control: UNITS };
    const unproven = (['unanswered', 'exit', 'unchanged'] as const).map((proof) => read.prove({ at, from: 'accessibility', outcome: Result.succeed({ proof, tried: [], popUps: [] }) }));
    assert.deepStrictEqual(unproven, [read, read, read]);
});

it('serves a menu level only while the item opening it read it in the current build, and states the containers verified in this build with the labels Accessibility read for their menu items, never one text recognition read', () => {
    const menu = observation({
        container: MENU,
        kind: 'menu',
        opened: instant(2),
        at: instant(2),
        opener: { container: LAYOUT, control: NEW },
        controls: {
            [RECENT]: { kind: 'item', role: 'AXMenuItem', label: { text: 'Recent' } },
            [CLOSE]: { kind: 'item', role: 'AXMenuItem', label: { text: 'Close' } },
            [CLOSE_ALL]: { kind: 'item', role: 'AXMenuItem', label: { text: 'C1ose A11', source: 'recognized' } },
        },
    });
    const [layout] = newDocument;
    const read = observedMap([layout, menu]);
    const [, later] = read.observe(Struct.assign(layout, { build: Option.some(BUILDS[1]), opened: DateTime.add(layout.at, { minutes: 9 }), at: DateTime.add(layout.at, { minutes: 9 }) }), OWNER);
    assert.deepStrictEqual(Option.map(read.menu(NEW), Struct.get('locator')), Option.some(MENU), 'the level its opener read in this build is served');
    assert.isTrue(Option.isNone(read.menu(RECENT)), 'an item that opened nothing serves no level');
    assert.isTrue(Option.isNone(later.menu(NEW)), 'a level read under an earlier build is read again');
    assert.deepStrictEqual(
        Option.map(read.known, ({ build, containers, labels }) => ({ build, containers: containers.toSorted(), labels: labels.toSorted() })),
        Option.some({ build: Option.some(BUILDS[0]), containers: [LAYOUT, MENU].toSorted(), labels: ['Close', 'Recent'] }),
    );
    assert.deepStrictEqual(Option.map(later.known, Struct.pick(['containers', 'labels'])), Option.some({ containers: [LAYOUT], labels: [] }), 'a new build verifies only what it read again, and holds no label of a menu it has not read');
});

it('reports appearances, relabels and changed descriptors without reporting unchanged reads', () => {
    const [layout, dialog] = newDocument;
    const [first, map] = InterfaceMap.empty.observe(dialog, OWNER);
    const units = dialog.controls[UNITS];
    const width = dialog.controls[WIDTH];
    assert.isDefined(units);
    assert.isDefined(width);
    const [relabeled] = map.observe(Struct.assign(dialog, { at: DateTime.add(dialog.at, { seconds: 30 }), controls: Record.set(dialog.controls, UNITS, Struct.assign(units, { label: Option.some({ text: 'Unit' }) })) }), OWNER);
    const [changed] = map.observe(Struct.assign(dialog, { controls: Record.set(dialog.controls, WIDTH, Struct.assign(width, { help: Option.some('Width in millimeters') })) }), OWNER);
    const [again] = map.observe(Struct.assign(dialog, { at: DateTime.add(dialog.at, { seconds: 30 }) }), OWNER);
    const [window] = InterfaceMap.empty.observe(layout, OWNER);
    assert.deepStrictEqual(
        { first, relabeled, changed, again, window },
        {
            first: [
                { _tag: 'Appeared', at: DIALOG },
                { _tag: 'Appeared', at: UNITS },
                { _tag: 'Appeared', at: WIDTH },
            ],
            relabeled: [{ _tag: 'Relabeled', at: UNITS, from: Option.some('Units'), to: Option.some('Unit') }],
            changed: [{ _tag: 'Changed', at: WIDTH }],
            again: [],
            window: [
                { _tag: 'Appeared', at: LAYOUT },
                { _tag: 'Appeared', at: NEW },
            ],
        },
    );
});

it('counts the containers of the newest build by kind, and lists each opener it never saw open until the container it opens is read', () => {
    const [, dialog] = newDocument;
    const zoom = '["AXPopUpButton","Zoom"]';
    const window = observation({
        container: LAYOUT,
        kind: 'window',
        controls: {
            [NEW]: { kind: 'item', role: 'AXMenuItem', label: { text: 'New Document…' } },
            [RECENT]: { kind: 'item', role: 'AXMenuItem', label: { text: 'Recent' }, opens: SUBMENU },
            [zoom]: { kind: 'choice', role: 'AXPopUpButton', label: { text: 'Zoom' } },
            [CLOSE]: { kind: 'item', role: 'AXMenuItem', label: { text: 'Close' } },
        },
    });
    const [, first] = InterfaceMap.empty.observe(window, OWNER);
    const [, opened] = first.observe(dialog, OWNER);
    const [, rebuilt] = opened.observe(Struct.assign(window, { build: Option.some(BUILDS[1]), opened: DateTime.add(window.at, { minutes: 9 }), at: DateTime.add(window.at, { minutes: 9 }) }), OWNER);
    assert.deepStrictEqual(
        Record.map({ first, opened, rebuilt }, ({ coverage, unopened }) => ({ coverage, unopened })),
        {
            first: {
                coverage: { containers: { window: 1 }, earlier: 0, unopened: 3 },
                unopened: [
                    { container: LAYOUT, control: NEW },
                    { container: LAYOUT, control: RECENT },
                    { container: LAYOUT, control: zoom },
                ],
            },
            opened: {
                coverage: { containers: { window: 1, dialog: 1 }, earlier: 0, unopened: 2 },
                unopened: [
                    { container: LAYOUT, control: RECENT },
                    { container: LAYOUT, control: zoom },
                ],
            },
            rebuilt: {
                coverage: { containers: { window: 1 }, earlier: 1, unopened: 2 },
                unopened: [
                    { container: LAYOUT, control: RECENT },
                    { container: LAYOUT, control: zoom },
                ],
            },
        },
        'an item ending in an ellipsis stays unopened until the dialog it opens is read, a menu item until its menu is, a choice until its options list, and a container read only in an earlier build counts apart',
    );
    assert.deepStrictEqual({ coverage: InterfaceMap.empty.coverage, unopened: InterfaceMap.empty.unopened }, { coverage: { containers: {}, earlier: 0, unopened: 0 }, unopened: [] }, 'an application never read holds no container and no opener');
});

it('holds each build once, newest first, when an earlier build runs again', () => {
    const [layout] = newDocument;
    const read = [BUILDS[0], BUILDS[1], BUILDS[0]].reduce((map, build, minute) => map.observe(Struct.assign(layout, { build: Option.some(build), opened: DateTime.add(layout.at, { minutes: minute }), at: DateTime.add(layout.at, { minutes: minute }) }), OWNER)[1], InterfaceMap.empty);
    assert.deepStrictEqual(read.application.builds, [BUILDS[0], BUILDS[1]]);
});

it('counts one epoch per opening when reads alternate between two open documents of one type', () => {
    const [layout] = newDocument;
    const read = [0, 1, 0, 1].reduce((map, opening, minute) => map.observe(Struct.assign(layout, { container: DOCUMENT, opened: DateTime.add(layout.at, { minutes: opening }), at: DateTime.add(layout.at, { minutes: minute }) }), OWNER)[1], InterfaceMap.empty);
    const entry = read.containers[DOCUMENT];
    assert.isDefined(entry);
    assert.deepStrictEqual({ container: entry.container.stats.seen, control: entry.controls[NEW]?.stats.seen }, { container: 2, control: 2 });
});
