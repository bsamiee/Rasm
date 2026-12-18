import { layer as nodeServicesLayer } from '@effect/platform-node/NodeServices';
import { assert, describe, it, layer } from '@effect/vitest';
import { assertDefined } from '@effect/vitest/utils';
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
import { Array, DateTime, Deferred, Effect, FileSystem, Layer, Option, Path, Predicate, Record, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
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
const OWNER = { username: 'alice', homedir: '/Users/alice' } as const;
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
const observation = (patch: Partial<typeof Element.Observation.Encoded>) => decodeObservation({ container: DOCUMENT, kind: 'window', build: BUILDS[0], opened: instant(0), at: instant(0), documents: [], conditions: [], controls: {}, layout: {}, values: {}, ...patch });
const observedMap = (reads: readonly (typeof Element.Observation.Type)[]) => reads.reduce((map, read) => map.observe(read, OWNER)[1], InterfaceMap.empty);
const customPointer = (tool: string, digest: string): typeof Element.Pointer.Type => ({ tool, cursor: { _tag: 'custom', digest, hotSpot: [2, 3], size: [12, 16] } });
const storageLayer = Effect.map(Effect.all([FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()), Path.Path]), ([folder, path]) => Catalog.layer(InterfaceMap.catalog, SqliteNode.layer({ filename: path.join(folder, 'map.sqlite') })));

const newDocument = [
    observation({ container: LAYOUT, kind: 'window', layer: 0, size: [1440, 900], conditions: [{ _tag: 'documents', held: false }, { _tag: 'modal' }], controls: { [NEW]: { kind: 'item', role: 'AXMenuItem', label: { text: 'New Document…' }, shortcut: { key: 'n', modifiers: ['command'] } } } }),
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
        controls: { [UNITS]: { kind: 'choice', role: 'AXPopUpButton', label: { text: 'Units' }, options: ['Inches', 'Millimeters', 'Points'] }, [WIDTH]: { kind: 'measure', role: 'AXButton', label: { text: 'Width' }, help: 'Page width', positional: true, parent: DIALOG } },
        layout: {
            [WIDTH]: [
                [24, 96],
                [120, 22],
            ],
        },
        values: { [UNITS]: 'Millimeters', [WIDTH]: '210 mm' },
    }),
] as const;

const toolbarDescription = (current: string, [rectangle, pen]: readonly [{ readonly label: string; readonly shortcut?: typeof Element.Shortcut.Type; readonly help?: string }, { readonly label: string; readonly shortcut?: typeof Element.Shortcut.Type; readonly help?: string }]) =>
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

const failedRoutes = (map: InterfaceMap) =>
    Record.get(map.containers, DIALOG).pipe(
        Option.flatMap(({ controls }) => Record.get(controls, UNITS)),
        Option.flatMap(({ route }) => route),
        Option.match({ onNone: (): readonly string[] => [], onSome: (route) => route.failed }),
    );

const storedReads = Effect.flatMap(SqlClient.SqlClient, (sql) => sql`SELECT locator, body ->> '$.container.stats.last' AS last FROM containers ORDER BY locator`);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('InterfaceMap.observe', () => {
    it.each(['toolbar', 'web'] as const)('remembers no %s', (kind) => {
        const [changes, map] = InterfaceMap.empty.observe(observation({ kind, controls: { [BUTTON]: BUTTON_SHAPE } }), OWNER);
        assert.deepStrictEqual(changes, []);
        assert.strictEqual(map, InterfaceMap.empty);
    });

    it.each([
        { name: 'two unexplained misses across two openings', openings: [1, 2], retired: Option.none(), changes: [] },
        { name: 'three unexplained misses in one opening', openings: [1, 1, 1], retired: Option.none(), changes: [] },
        { name: 'three unexplained misses across two openings', openings: [1, 1, 2], retired: Option.some(BUILDS[0]), changes: [{ _tag: 'Retired', at: BUTTON }] },
    ])('retires a control of the same build only after three unexplained misses across two openings: $name', ({ openings, retired, changes }) => {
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

    it('retires nothing from a truncated read of a newer build', () => {
        const initial = observedMap([observation({ controls: { [BUTTON]: BUTTON_SHAPE } })]);
        const [changes, next] = initial.observe(observation({ build: BUILDS[1], opened: instant(1), at: instant(1), truncated: true }), OWNER);
        assert.deepStrictEqual(changes, []);
        assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[BUTTON], initial.containers[DOCUMENT]?.controls[BUTTON]);
        assert.deepStrictEqual(next.application.builds, [BUILDS[1], BUILDS[0]]);
    });

    it('keeps a control absent under another condition, recording both conditions', () => {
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

    it('counts no explained miss toward retirement', () => {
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

    it('retires a control at its first unexplained absence from a newer build', () => {
        const initial = observedMap([observation({ controls: { [BUTTON]: BUTTON_SHAPE } })]);
        const [changes, next] = initial.observe(observation({ build: BUILDS[1], at: instant(1), opened: instant(1) }), OWNER);
        assert.deepStrictEqual(changes, [{ _tag: 'Retired', at: BUTTON }]);
        assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.some(BUILDS[1]));
    });

    it('keeps a control that returned after retirement through later misses of that build', () => {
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

    it('forgets a retired control two builds later', () => {
        const initial = observedMap([observation({ controls: { [BUTTON]: BUTTON_SHAPE } })]);
        const [, retired] = initial.observe(observation({ build: BUILDS[1], opened: instant(1), at: instant(1) }), OWNER);
        const [, oneLater] = retired.observe(observation({ build: '23.0.0', opened: instant(2), at: instant(2) }), OWNER);
        const [, twoLater] = oneLater.observe(observation({ build: '24.0.0', opened: instant(3), at: instant(3) }), OWNER);
        assert.deepStrictEqual(oneLater.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.some(BUILDS[1]));
        const entry = twoLater.containers[DOCUMENT];
        assertDefined(entry);
        assert.isFalse(Record.has(entry.controls, BUTTON));
    });

    it('matches each positional control of a newer build to the nearest overlapping one', () => {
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
        assertDefined(entry);
        assert.deepStrictEqual(changes, []);
        assert.deepStrictEqual(Record.keys(entry.controls).toSorted(), ['renamedFirst', 'renamedSecond']);
        assert.deepStrictEqual(
            Record.map(entry.controls, (control) => ({ frame: control.frame, ...Struct.pick(control.stats, ['seen', 'first', 'since', 'verified']) })),
            {
                renamedFirst: {
                    frame: Option.some([
                        [32, 22],
                        [50, 40],
                    ] as const),
                    seen: 3,
                    first: DateTime.makeUnsafe(START),
                    since: Option.some(BUILDS[0]),
                    verified: Option.some(BUILDS[1]),
                },
                renamedSecond: {
                    frame: Option.some([
                        [54, 21],
                        [50, 40],
                    ] as const),
                    seen: 2,
                    first: DateTime.makeUnsafe(START + 60_000),
                    since: Option.some(BUILDS[0]),
                    verified: Option.some(BUILDS[1]),
                },
            },
        );
    });

    it.each([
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
    ] as const)('matches no positional control across $name', ({ build, shape, layout }) => {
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
        assert.deepStrictEqual(changes.filter(Predicate.isTagged('Appeared')), [{ _tag: 'Appeared', at: 'renamed' }]);
        const entry = next.containers[DOCUMENT];
        assertDefined(entry);
        assert.isTrue(Record.has(entry.controls, 'old'));
        const { renamed } = entry.controls;
        assertDefined(renamed);
        assert.deepStrictEqual(Struct.pick(renamed.stats, ['seen', 'first', 'since']), { seen: 1, first: DateTime.makeUnsafe(START + 60_000), since: Option.some(build) });
    });

    it.each([
        { name: 'changed within a build', build: BUILDS[0], options: ['Gamma', 'Delta', 'Epsilon'], expected: { count: 3 } },
        { name: 'changed in a new build', build: BUILDS[1], options: ['Gamma', 'Delta'], expected: ['Gamma', 'Delta'] },
    ])('keeps options as a list until they change within a build: $name', ({ build, options, expected }) => {
        const initial = observedMap([observation({ controls: { [UNITS]: { kind: 'choice', role: 'AXPopUpButton', options: ['Alpha', 'Beta'] } } })]);
        const [, next] = initial.observe(observation({ build, opened: instant(1), at: instant(1), controls: { [UNITS]: { kind: 'choice', role: 'AXPopUpButton', options } } }), OWNER);
        assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[UNITS]?.options, Option.some(expected));
    });

    it('counts options that once changed within a build in later builds', () => {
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
        { text: 'alice, alice!', expected: '<private>, <private>!' },
        { text: 'alices malice alice2 2alice', expected: 'alices malice alice2 2alice' },
        { text: '𐐀alice alice𐐀', expected: '𐐀alice alice𐐀' },
        { text: 'óalice alicé', expected: 'óalice alicé' },
        { text: '(alice)_alice', expected: '(<private>)_<private>' },
        { text: '/Users/alice/Notes', expected: '~/Notes' },
    ])('redacts the user name and home only as whole words: $text', ({ text, expected }) => {
        const read = observedMap([observation({ title: text })]);
        assert.deepStrictEqual(read.containers[DOCUMENT]?.container.title, Option.some(expected));
    });

    it('redacts the path, name, and stem of an open document from every text it stores', () => {
        const read = observedMap([
            observation({
                title: 'draft.canvas — Preview',
                documents: ['/tmp/work/draft.canvas'],
                conditions: [{ _tag: 'value', at: UNITS, value: 'draft' }],
                controls: { [UNITS]: { kind: 'choice', role: 'AXPopUpButton', label: { text: 'Open draft' }, help: 'Read /tmp/work/draft.canvas', options: ['draft.canvas', 'drafts'] } },
                values: { [UNITS]: 'draft.canvas' },
            }),
        ]);
        const entry = read.containers[DOCUMENT];
        const control = entry?.controls[UNITS];
        assert.deepStrictEqual(entry?.container.title, Option.some('<private> — Preview'));
        assert.deepStrictEqual(entry?.container.scopes.map(Struct.get('atoms')), [[{ _tag: 'value', at: UNITS, value: '<private>' }]]);
        assert.deepStrictEqual(control?.label, Option.some({ text: 'Open <private>' }));
        assert.deepStrictEqual(control?.help, Option.some('Read <private>'));
        assert.deepStrictEqual(control?.options, Option.some(['<private>', 'drafts']));
        assert.deepStrictEqual(control?.value, Option.some('<private>'));
    });

    it('keeps a menu and the submenu it opened across a truncated read', () => {
        const menu = observation({
            container: MENU,
            kind: 'menu',
            controls: { [RECENT]: { kind: 'item', role: 'AXMenuItem', label: { text: 'Recent' } }, [CLOSE]: { kind: 'item', role: 'AXMenuItem', label: { text: 'Close' }, separated: true }, [CLOSE_ALL]: { kind: 'item', role: 'AXMenuItem', label: { text: 'Close All' }, alternate: CLOSE } },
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

    it('counts each opening once when reads alternate between two documents', () => {
        const [layout] = newDocument;
        const read = [0, 1, 0, 1].reduce((map, opening, minute) => map.observe(Struct.assign(layout, { container: DOCUMENT, opened: DateTime.add(layout.at, { minutes: opening }), at: DateTime.add(layout.at, { minutes: minute }) }), OWNER)[1], InterfaceMap.empty);
        const entry = read.containers[DOCUMENT];
        assertDefined(entry);
        assert.deepStrictEqual({ container: entry.container.stats.seen, control: entry.controls[NEW]?.stats.seen }, { container: 2, control: 2 });
    });

    it('keeps the eight newest builds, each once', () => {
        const [layout] = newDocument;
        const history = ['b1', 'b2', 'b3', 'b4', 'b5', 'b6', 'b7', 'b8', 'b9', 'b3'].reduce((map, build, minute) => map.observe(Struct.assign(layout, { build: Option.some(build), opened: DateTime.add(layout.at, { minutes: minute }), at: DateTime.add(layout.at, { minutes: minute }) }), OWNER)[1], InterfaceMap.empty);
        assert.deepStrictEqual(history.application.builds, ['b3', 'b9', 'b8', 'b7', 'b6', 'b5', 'b4', 'b2']);
    });

    it('reports what appeared, was relabeled, or changed', () => {
        const [, dialog] = newDocument;
        const [first, map] = InterfaceMap.empty.observe(dialog, OWNER);
        const units = dialog.controls[UNITS];
        const width = dialog.controls[WIDTH];
        assertDefined(units);
        assertDefined(width);
        const [relabeled] = map.observe(Struct.assign(dialog, { at: DateTime.add(dialog.at, { seconds: 30 }), controls: Record.set(dialog.controls, UNITS, Struct.assign(units, { label: Option.some({ text: 'Unit' }) })) }), OWNER);
        const [changed] = map.observe(Struct.assign(dialog, { controls: Record.set(dialog.controls, WIDTH, Struct.assign(width, { help: Option.some('Width in millimeters') })) }), OWNER);
        const [again] = map.observe(Struct.assign(dialog, { at: DateTime.add(dialog.at, { seconds: 30 }) }), OWNER);
        assert.deepStrictEqual(
            { first, relabeled, changed, again },
            {
                first: [
                    { _tag: 'Appeared', at: DIALOG },
                    { _tag: 'Appeared', at: UNITS },
                    { _tag: 'Appeared', at: WIDTH },
                ],
                relabeled: [{ _tag: 'Relabeled', at: UNITS, from: Option.some('Units'), to: Option.some('Unit') }],
                changed: [{ _tag: 'Changed', at: WIDTH }],
                again: [],
            },
        );
    });
});

describe(InterfaceMap, () => {
    it('serves the label learned from a selected option while the source lists it under another', () => {
        const first = new InterfaceMap({ application: { builds: [BUILDS[0]], options: {}, cursors: {} }, containers: {} });
        const [learned, once] = first.learn(toolbarDescription('Rectangle Tool', [{ label: 'Rectangle Tool' }, { label: 'PEN_TOOL' }]));
        const [served, twice] = once.learn(toolbarDescription('Pen Tool', [{ label: 'RECTANGLE_TOOL' }, { label: 'Pen Tool' }]));
        assert.deepStrictEqual<unknown>(optionFacts(learned), [{ label: 'Rectangle Tool' }, { label: 'PEN_TOOL' }]);
        assert.deepStrictEqual<unknown>(optionFacts(served), [{ label: 'Rectangle Tool' }, { label: 'Pen Tool' }]);
        const [updated] = new InterfaceMap({ application: { builds: [BUILDS[1], BUILDS[0]], options: twice.application.options, cursors: {} }, containers: {} }).learn(toolbarDescription('SELECTION_TOOL', [{ label: 'RECTANGLE_TOOL' }, { label: 'PEN_TOOL' }]));
        assert.deepStrictEqual<unknown>(optionFacts(updated), [{ label: 'RECTANGLE_TOOL' }, { label: 'PEN_TOOL' }]);
    });

    it('serves the shortcut and help learned from a selected option listed later by its id alone', () => {
        const pen = { label: 'Pen Tool', shortcut: { key: 'p', modifiers: [] }, help: 'Draw a path' } as const;
        const [, learned] = new InterfaceMap({ application: { builds: [BUILDS[0]], options: {}, cursors: {} }, containers: {} }).learn(toolbarDescription('Pen Tool', [{ label: 'RECTANGLE_TOOL' }, pen]));
        const [served] = learned.learn(toolbarDescription('RECTANGLE_TOOL', [{ label: 'RECTANGLE_TOOL' }, { label: 'PEN_TOOL' }]));
        assert.deepStrictEqual<unknown>(optionFacts(served), [{ label: 'RECTANGLE_TOOL' }, pen]);
    });

    it.each([
        { name: 'it already learned', current: 'Pen Tool', pen: 'Pen Tool' },
        { name: 'when none is selected', current: 'SELECTION_TOOL', pen: 'PEN_TOOL' },
    ])('learns nothing from options $name', ({ current, pen }) => {
        const [, learned] = new InterfaceMap({ application: { builds: [BUILDS[0]], options: {}, cursors: {} }, containers: {} }).learn(toolbarDescription('Pen Tool', [{ label: 'RECTANGLE_TOOL' }, { label: 'Pen Tool' }]));
        assert.strictEqual(learned.learn(toolbarDescription(current, [{ label: 'RECTANGLE_TOOL' }, { label: pen }]))[1], learned);
    });

    it('starts a write at the route last proven in this build, keeping each route that failed', () => {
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
                    { route: 'focused', failure: AutomationError.of({ _tag: 'Reported', code: 'readBack' }, 'value') },
                ],
                popUps: [],
                disturbed: [],
            }),
        });
        const failed = passed.prove({ at, from: 'window', outcome: Result.fail(AutomationError.of({ _tag: 'Reported', code: 'readBack' }, 'every route from window failed read-back')) });
        const [, dialog] = newDocument;
        const [, rebuilt] = passed.observe(Struct.assign(dialog, { build: Option.some(BUILDS[1]), opened: DateTime.add(dialog.at, { minutes: 5 }), at: DateTime.add(dialog.at, { minutes: 5 }) }), OWNER);
        assert.deepStrictEqual({ unread: read.route(at), passed: passed.route(at), failed: failed.route(at), rebuilt: rebuilt.route(at) }, { unread: Option.none(), passed: Option.some('window'), failed: Option.none(), rebuilt: Option.none() });
        assert.deepStrictEqual({ passed: failedRoutes(passed), failed: failedRoutes(failed) }, { passed: ['accessibility', 'focused'], failed: ['accessibility', 'focused', 'window'] });
        assert.strictEqual(passed.prove({ at: { container: DIALOG, control: '["AXButton","Missing"]' }, from: 'accessibility', outcome: Result.fail(AutomationError.of({ _tag: 'Absent' }, 'gone')) }), passed);
    });

    it('remembers where a write started when only the focused route passed', () => {
        const at = { container: DIALOG, control: UNITS };
        const focused = observedMap(newDocument).prove({ at, from: 'accessibility', outcome: Result.succeed({ proof: 'change', route: { _tag: 'focused', number: 7 }, tried: [], popUps: [], disturbed: [] }) });
        const reread = Record.get(focused.containers, DIALOG).pipe(
            Option.map(Schema.encodeSync(InterfaceMap.Entry)),
            Option.flatMap((entry) =>
                Option.map(
                    Record.modify(entry.controls, UNITS, (control) => ({ ...control, route: { failed: [], ...control.route, passed: 'focused' as const } })),
                    (controls) => ({ ...entry, controls }),
                ),
            ),
            Option.map(Schema.decodeUnknownSync(InterfaceMap.Entry)),
            Option.map((entry) => new InterfaceMap({ application: focused.application, containers: { ...focused.containers, [DIALOG]: entry } })),
        );
        assert.deepStrictEqual({ remembered: focused.route(at), stored: Option.map(reread, (map) => map.route(at)) }, { remembered: Option.some('accessibility'), stored: Option.some(Option.none()) });
    });

    it('learns no route from a step that proved nothing', () => {
        const read = observedMap(newDocument);
        const at = { container: DIALOG, control: UNITS };
        const unproven = (['unanswered', 'exit', 'unchanged'] as const).map((proof) => read.prove({ at, from: 'accessibility', outcome: Result.succeed({ proof, tried: [], popUps: [], disturbed: [] }) }));
        assert.deepStrictEqual(unproven, [read, read, read]);
    });

    it('counts the tools seen with each custom cursor of the newest build', () => {
        const initial = observedMap([observation({})]);
        const learned = [customPointer('draw', 'digest-a'), customPointer('select', 'digest-a'), customPointer('draw', 'digest-a'), customPointer('select', 'digest-b')].reduce((map, pointer) => map.observePointer(pointer), initial);
        assert.deepStrictEqual(learned.cursor('digest-a'), Option.some({ draw: 2, select: 1 }));
        assert.deepStrictEqual(learned.cursor('digest-b'), Option.some({ select: 1 }));
        const [, rebuilt] = learned.observe(observation({ build: BUILDS[1] }), OWNER);
        assert.deepStrictEqual(rebuilt.cursor('digest-a'), Option.none());
        assert.deepStrictEqual(rebuilt.observePointer(customPointer('select', 'digest-a')).cursor('digest-a'), Option.some({ select: 1 }));
    });

    it('counts no system cursor', () => {
        const map = observedMap([observation({})]);
        assert.strictEqual(map.observePointer({ tool: 'draw', cursor: { _tag: 'system', name: 'arrow' } }), map);
    });

    it('counts the containers of the newest build by kind beside each opener it never saw open', () => {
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
        );
        assert.deepStrictEqual({ coverage: InterfaceMap.empty.coverage, unopened: InterfaceMap.empty.unopened }, { coverage: { containers: {}, earlier: 0, unopened: 0 }, unopened: [] });
    });

    const legacy = '["AXMenuItem","Legacy"]';
    const [layout] = newDocument;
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
            [legacy]: { kind: 'item', role: 'AXMenuItem', label: { text: 'Legacy' } },
        },
    });
    const rebuiltMenu = Struct.assign(menu, { build: Option.some(BUILDS[1]), opened: DateTime.add(menu.at, { minutes: 1 }), at: DateTime.add(menu.at, { minutes: 1 }), controls: Record.remove(menu.controls, legacy) });
    const read = observedMap([layout, menu]);
    const [, rebuilt] = read.observe(rebuiltMenu, OWNER);
    const [, replaced] = read.observe(Struct.assign(layout, { build: Option.some(BUILDS[1]), opened: DateTime.add(layout.at, { minutes: 9 }), at: DateTime.add(layout.at, { minutes: 9 }) }), OWNER);

    it('serves the menu an item opened until a newer build is read', () => {
        assert.deepStrictEqual(Option.map(read.menu(NEW), Struct.get('locator')), Option.some(MENU));
        assert.deepStrictEqual(read.menu(RECENT), Option.none());
        assert.deepStrictEqual(replaced.menu(NEW), Option.none());
    });

    it.each([
        { name: 'both containers of its only build', map: read, known: { build: Option.some(BUILDS[0]), containers: [LAYOUT, MENU], labels: ['Close', 'Legacy', 'Recent'] } },
        { name: 'a menu read again without its retired item', map: rebuilt, known: { build: Option.some(BUILDS[1]), containers: [MENU], labels: ['Close', 'Recent'] } },
        { name: 'a newer build whose menu was not read', map: replaced, known: { build: Option.some(BUILDS[1]), containers: [LAYOUT], labels: [] } },
    ])('knows the containers and Accessibility menu labels of the newest build: $name', ({ map, known }) => {
        assert.deepStrictEqual(
            Option.map(map.known, ({ build, containers, labels }) => ({ build, containers: containers.toSorted(), labels: labels.toSorted() })),
            Option.some({ ...known, containers: known.containers.toSorted() }),
        );
    });
});

layer(nodeServicesLayer, { buildPerTest: true })('InterfaceMap storage', (suite) => {
    suite.effect(
        'reads back on a second start every container the first start wrote',
        Effect.fnUntraced(function* () {
            const opened = yield* storageLayer;
            const written = yield* InterfaceMap.open(BUNDLE, 'en', OWNER).pipe(
                Effect.tap(({ observe }) => Effect.forEach(newDocument, observe)),
                Effect.flatMap(Struct.get('present')),
                Effect.scoped,
                Effect.provide(opened),
            );
            assert.deepStrictEqual(Record.keys(written.containers).toSorted(), [DIALOG, LAYOUT].toSorted());
            assert.deepStrictEqual(yield* InterfaceMap.read(BUNDLE, 'en').pipe(Effect.provide(Layer.fresh(opened))), written);
        }),
    );

    suite.effect(
        'writes a container only when a read changed what it remembers',
        Effect.fnUntraced(function* () {
            const opened = yield* storageLayer;
            const [, dialog] = newDocument;
            yield* Effect.gen(function* () {
                const map = yield* InterfaceMap.open(BUNDLE, 'en', OWNER);
                yield* Effect.forEach(newDocument, map.observe);
                assert.deepStrictEqual(yield* storedReads, [
                    { locator: DIALOG, last: instant(1) },
                    { locator: LAYOUT, last: instant(0) },
                ]);
                yield* Effect.forEach(newDocument, (read) => map.observe(Struct.assign(read, { at: DateTime.add(read.at, { minutes: 1 }) })));
                assert.deepStrictEqual(yield* storedReads, [
                    { locator: DIALOG, last: instant(1) },
                    { locator: LAYOUT, last: instant(0) },
                ]);
                const { [LAYOUT]: opener } = (yield* map.present).containers;
                assertDefined(opener);
                assert.deepStrictEqual(opener.controls[NEW]?.opens, Option.some(DIALOG));
                yield* map.observe(Struct.assign(dialog, { opened: DateTime.add(dialog.at, { minutes: 2 }), at: DateTime.add(dialog.at, { minutes: 2 }) }));
                assert.strictEqual((yield* map.present).containers[LAYOUT], opener);
            }).pipe(Effect.scoped, Effect.provide(opened));
            assert.deepStrictEqual(yield* storedReads.pipe(Effect.provide(Layer.fresh(opened))), [
                { locator: DIALOG, last: instant(3) },
                { locator: LAYOUT, last: instant(0) },
            ]);
        }),
    );

    suite.effect.each([
        { name: 'a label stored as bare text', corrupt: (sql: SqlClient.SqlClient) => sql`UPDATE containers SET body = replace(body, '"label":{"text":"Apply"}', '"label":"Apply"') WHERE locator = ${DOCUMENT}` },
        { name: 'a container condition it does not hold', corrupt: (sql: SqlClient.SqlClient) => sql`UPDATE containers SET body = json_set(body, '$.container.scopes[0].atoms[0]', 2) WHERE locator = ${DOCUMENT}` },
        { name: 'a control condition it does not hold', corrupt: (sql: SqlClient.SqlClient) => sql`UPDATE containers SET body = json_set(body, '$.controls.apply.presence.present[0]', 2) WHERE locator = ${DOCUMENT}` },
    ])(
        'drops a stored container with $name until it is read again',
        Effect.fnUntraced(function* ({ corrupt }) {
            const opened = yield* storageLayer;
            const present = [{ _tag: 'documents', held: true }] as const;
            const absent = [{ _tag: 'documents', held: false }] as const;
            const read = observation({ conditions: present, controls: { apply: BUTTON_SHAPE } });
            const missed = observation({ conditions: absent, at: instant(1) });
            const neighbor = observation({ container: LAYOUT });

            const written = yield* Effect.gen(function* () {
                const sql = yield* SqlClient.SqlClient;
                const map = yield* InterfaceMap.open(BUNDLE, 'en', OWNER);
                yield* Effect.forEach([read, missed, neighbor], map.observe);
                yield* corrupt(sql);
                return yield* map.present;
            }).pipe(Effect.scoped, Effect.provide(opened));

            const stale = yield* InterfaceMap.read(BUNDLE, 'en').pipe(Effect.provide(Layer.fresh(opened)));
            assert.deepStrictEqual(stale, new InterfaceMap({ application: written.application, containers: Record.remove(written.containers, DOCUMENT) }));

            const rewritten = yield* InterfaceMap.open(BUNDLE, 'en', OWNER).pipe(
                Effect.flatMap(({ observe }) => observe(read)),
                Effect.andThen(InterfaceMap.read(BUNDLE, 'en')),
                Effect.scoped,
                Effect.provide(Layer.fresh(opened)),
            );
            assert.deepStrictEqual(rewritten.containers[DOCUMENT]?.controls['apply']?.label, Option.some({ text: 'Apply' }));
            assert.deepStrictEqual(
                (yield* TestConsole.logLines).filter((line) => Predicate.isObject(line) && !Error.isError(line)),
                [{ bundle: BUNDLE, language: 'en', table: 'containers', locator: DOCUMENT }],
            );
        }),
    );

    suite.effect(
        'holds one map per application and language across its instances',
        Effect.fnUntraced(function* () {
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const decodeInstance = Schema.decodeEffect(Instance.fields.instance);
            const [firstId, secondId, frenchId, unrelatedId] = yield* Effect.all([decodeInstance('101@1001'), decodeInstance('102@1002'), decodeInstance('103@1003'), decodeInstance('104@1004')]);
            const first = { instance: firstId, identifier: BUNDLE, language: 'en' };
            const second = { ...first, instance: secondId };
            const french = { ...first, instance: frenchId, language: 'fr' };
            const unrelated = { ...first, instance: unrelatedId, identifier: 'example.synthetic.other' };
            const observed = observation({ controls: { [BUTTON]: BUTTON_SHAPE } });
            const different = observation({ container: LAYOUT, title: 'Separate language' });
            const running = yield* SubscriptionRef.make<readonly Instance[]>(
                [first, second, french, unrelated].map((watched) => Instance.make({ ...watched, url: new URL('file:///Synthetic.app'), state: { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] }, listeningPorts: Result.succeed([]) })),
            );
            const installed = yield* SubscriptionRef.make<typeof Installation.Listing.Type>({ installations: [], unreadable: [] });
            const delivered = yield* Deferred.make<void>();
            const observations = Stream.make(Event.cases.observed.make({ instance: firstId, identifier: BUNDLE, language: 'en', observation: observed }), Event.cases.observed.make({ instance: firstId, language: 'en', observation: observation({ container: 'unidentified' }) })).pipe(
                Stream.onEnd(Deferred.succeed(delivered, undefined)),
            );

            const maps = InterfaceMap.layer(folder, OWNER).pipe(Layer.provide(Layer.mock(AutomationClient, { running, installed, observations })));
            yield* Effect.gen(function* () {
                const store = yield* InterfaceMap.Store;
                yield* Deferred.await(delivered);
                const english = (yield* store.read(BUNDLE))['en'];
                assertDefined(english);
                assert.deepStrictEqual(Record.keys(english.containers), [DOCUMENT]);

                yield* store.use(first, (map) => map.observe(Struct.assign(observed, { at: DateTime.add(observed.at, { seconds: 10 }) })));
                const shared = yield* store.use(second, Struct.get('present'));
                assert.deepStrictEqual(Record.keys(shared.containers), [DOCUMENT]);
                assert.deepStrictEqual(shared.containers[DOCUMENT]?.container.stats.last, DateTime.makeUnsafe(START + 10_000));
                assert.deepStrictEqual(yield* store.use(french, Struct.get('present')), InterfaceMap.empty);
                assert.deepStrictEqual(yield* store.use(unrelated, Struct.get('present')), InterfaceMap.empty);

                yield* store.use(french, (map) => map.observe(different));
                assert.deepStrictEqual(
                    Record.map(yield* store.read(BUNDLE), (map) => Record.keys(map.containers)),
                    { en: [DOCUMENT], fr: [LAYOUT] },
                );
            }).pipe(Effect.provide(maps));
        }),
    );
});
