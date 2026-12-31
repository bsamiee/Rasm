import { assert, describe, it } from '@effect/vitest';
import { assertDefined } from '@effect/vitest/utils';
import { Action } from '@rasm/macos-automation/action';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import type { Shortcut } from '@rasm/macos-automation/interface/shortcut';
import type { InterfaceSnapshot } from '@rasm/macos-automation/interface/snapshot';
import type { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { Array, DateTime, Formatter, HashMap, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { SampleApplication } from '#/interface/sample-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const optionFacts = ({ containers }: InterfaceDescription) => Array.flatMap(containers, ({ controls }) => Array.flatMap(controls, ({ options = [] }) => Array.map(options, (option) => Struct.omit(option, ['locator']))));

// --- [FIXTURES] ------------------------------------------------------------------------

const { BUILDS, BUTTON, BUTTON_SHAPE, DIALOG, DOCUMENT, LAYOUT, NEW, NEW_ITEM, OWNER, RECENT, RECENT_ITEM, START, UNITS, UNIT_CHOICE, WIDTH, locate, newDocument, observation } = SampleApplication;
const [CLOSE, CLOSE_ITEM] = locate({ kind: 'item', role: 'AXMenuItem', label: { text: 'Close' } });
const [CLOSE_ALL, CLOSE_ALL_ITEM] = locate({ ...CLOSE_ITEM, label: { text: 'Close All' }, alternate: CLOSE });
const MENU_PATH = ['AXMenuBarItem', 'Window', 'AXMenu'] as const;
const MENU = Formatter.formatJson(MENU_PATH);
const SUBMENU = Formatter.formatJson([...MENU_PATH, RECENT_ITEM.role, RECENT_ITEM.label.text, 'AXMenu']);
const POSITIONAL = { ...BUTTON_SHAPE, positional: true } as const;
const SHOWN = { controls: { [BUTTON]: BUTTON_SHAPE } };
const TOGGLE = '["AXCheckBox","Facing Pages"]';
const TOOLBAR: typeof InterfaceDescription.LocatorPath.Type = [['toolbar', 'tool']];
const PEN: typeof InterfaceDescription.LocatorPath.Type = Array.append(TOOLBAR, ['tool', 'PEN_TOOL'] as const);
const RECTANGLE: typeof InterfaceDescription.LocatorPath.Type = Array.append(TOOLBAR, ['tool', 'RECTANGLE_TOOL'] as const);

const customPointer = (tool: string, digest: string): typeof InterfaceTree.Pointer.Type => ({ tool, cursor: { _tag: 'custom', digest, hotSpot: [2, 3], size: [12, 16] } });

const failedRoutes = (map: InterfaceMap) =>
    Record.get(map.containers, DIALOG).pipe(
        Option.flatMap(({ controls }) => Record.get(controls, UNITS)),
        Option.flatMap(({ routes }) => HashMap.get(routes, map.build)),
        Option.match({ onNone: (): readonly string[] => [], onSome: (route) => route.failed }),
    );

const observedMap = (reads: readonly InterfaceSnapshot[], initial = InterfaceMap.empty) => reads.reduce((map, read) => map.observe(read, OWNER)[1], initial);

const toolbarDescription = (current: string, [rectangle, pen]: readonly [{ readonly label: string; readonly shortcut?: Shortcut; readonly help?: string }, { readonly label: string; readonly shortcut?: Shortcut; readonly help?: string }]) =>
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

// --- [TESTS] ---------------------------------------------------------------------------

describe('InterfaceMap.observe', () => {
    it.each(['toolbar', 'web'] as const)('remembers no %s', (kind) => {
        const [changes, map] = InterfaceMap.empty.observe(observation({ kind, controls: { [BUTTON]: BUTTON_SHAPE } }), OWNER);
        assert.deepStrictEqual(changes, []);
        assert.strictEqual(map, InterfaceMap.empty);
    });

    it.each([
        { name: 'seen once and gone from four openings', openings: [SHOWN, {}, {}, {}, {}], retired: Option.none() },
        { name: 'seen once and gone from five', openings: [SHOWN, {}, {}, {}, {}, {}], retired: Option.some(BUILDS[0]) },
        { name: 'seen in each of 17 openings and gone from one', openings: [...Array.replicate(SHOWN, 17), {}], retired: Option.none() },
        { name: 'seen in each of 19 and gone from one', openings: [...Array.replicate(SHOWN, 19), {}], retired: Option.some(BUILDS[0]) },
        { name: 'seen in every other opening and gone from three', openings: [SHOWN, {}, SHOWN, {}, SHOWN, {}, SHOWN, {}, {}, {}], retired: Option.none() },
        { name: 'gone from two openings where one chance in five is enough', openings: [SHOWN, {}, {}], policy: { significance: 0.2 }, retired: Option.some(BUILDS[0]) },
    ])('retires a control of the same build once its absence is no accident: $name', ({ openings, policy, retired }) => {
        const reads = openings.map((opening, minute) => observation({ at: minute, controls: {}, ...opening }));
        const start: ReturnType<InterfaceMap['observe']> = [[], InterfaceMap.empty];
        const states = Array.scan(reads, start, ([, map], read) => map.observe(read, OWNER, policy));
        const [changes, last] = Array.lastNonEmpty(states);
        assert.deepStrictEqual(last.containers[DOCUMENT]?.controls[BUTTON]?.retired, retired);
        assert.deepStrictEqual(changes, Option.toArray(Option.as(retired, { _tag: 'Retired', locator: BUTTON })));
    });

    it('counts one absence per opening, however often its container is read and whichever document it shows', () => {
        const [first, second] = [0, 1].map(
            (opened) =>
                (at: number, controls: Parameters<typeof observation>[0] = {}) =>
                    observation({ ...controls, opened, at }),
        );
        assertDefined(first);
        assertDefined(second);
        const map = observedMap([first(0, SHOWN), ...Array.makeBy(10, (round) => [second(2 * round + 1), first(2 * round + 2, SHOWN)]).flat(), ...Array.makeBy(20, (index) => second(index + 30))]);
        const control = map.containers[DOCUMENT]?.controls[BUTTON];
        assert.deepStrictEqual({ retired: control?.retired, absent: control?.stats.absent.openings, seen: control?.stats.seen }, { retired: Option.none(), absent: 1, seen: 1 });
    });

    it('retires nothing from a truncated read of a newer build', () => {
        const initial = observedMap([observation({ controls: { [BUTTON]: BUTTON_SHAPE } })]);
        const [changes, next] = initial.observe(observation({ build: BUILDS[1], at: 1, truncated: true }), OWNER);
        assert.deepStrictEqual(changes, []);
        assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[BUTTON], initial.containers[DOCUMENT]?.controls[BUTTON]);
        assert.deepStrictEqual(next.application.builds, [BUILDS[1], BUILDS[0]]);
    });

    it('keeps a control absent under another condition, recording both conditions', () => {
        const present = [{ _tag: 'value', at: TOGGLE, value: true }] as const;
        const absent = [{ _tag: 'value', at: TOGGLE, value: false }] as const;
        const read = observation({ controls: { [BUTTON]: BUTTON_SHAPE }, conditions: present });
        const initial = observedMap([read]);
        const rebuilt = observation({ build: BUILDS[1], at: 1, conditions: absent });
        const [changes, next] = initial.observe(rebuilt, OWNER);
        assert.deepStrictEqual(changes, []);
        assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[BUTTON]?.presence, Option.some({ present, absent }));
        assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.none());
    });

    it('keeps the condition a control was seen under when a truncated page of the same instant shows another', () => {
        const present = [{ _tag: 'value', at: TOGGLE, value: true }] as const;
        const absent = [{ _tag: 'value', at: TOGGLE, value: false }] as const;
        const seen = observedMap([observation({ controls: { [BUTTON]: BUTTON_SHAPE }, conditions: present })]);
        const page = observation({ conditions: absent, truncated: true });
        const paged = observedMap([page], seen);
        assert.strictEqual(paged.containers[DOCUMENT]?.container.readings.length, 1);
        assert.deepStrictEqual(observedMap([page], paged).containers, paged.containers);
        const [changes, rebuilt] = paged.observe(observation({ build: BUILDS[1], at: 1, conditions: absent }), OWNER);
        assert.deepStrictEqual(changes, []);
        const control = rebuilt.containers[DOCUMENT]?.controls[BUTTON];
        assert.deepStrictEqual({ presence: control?.presence, retired: control?.retired, absences: control?.stats.absent.openings }, { presence: Option.some({ present, absent }), retired: Option.none(), absences: 0 });
    });

    it('counts no explained miss toward retirement', () => {
        const present = [{ _tag: 'value', at: TOGGLE, value: true }] as const;
        const absent = [{ _tag: 'value', at: TOGGLE, value: false }] as const;
        const paths = [present, absent, absent, present] as const;
        const map = observedMap([observation({ conditions: present, controls: { [BUTTON]: BUTTON_SHAPE } }), ...paths.map((conditions, index) => observation({ conditions, at: index + 1 }))]);
        const entry = map.containers[DOCUMENT]?.controls[BUTTON];
        assert.deepStrictEqual(entry?.retired, Option.none());
        assert.strictEqual(entry?.stats.absent.openings, 2);
        const [changes, returned] = map.observe(observation({ conditions: present, at: 5, controls: { [BUTTON]: BUTTON_SHAPE } }), OWNER);
        assert.deepStrictEqual(changes, []);
        assert.deepStrictEqual(returned.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.none());
    });

    it('retires a control at its first unexplained absence from a newer build', () => {
        const initial = observedMap([observation({ controls: { [BUTTON]: BUTTON_SHAPE } })]);
        const [changes, next] = initial.observe(observation({ build: BUILDS[1], at: 1 }), OWNER);
        assert.deepStrictEqual(changes, [{ _tag: 'Retired', locator: BUTTON }]);
        assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.some(BUILDS[1]));
    });

    it('keeps a control that returned after retirement through later misses of that build', () => {
        const read = observation({ controls: { [BUTTON]: BUTTON_SHAPE } });
        const prior = observedMap([read, observation({ build: BUILDS[1], at: 1 })]);
        const [returned, restored] = prior.observe(observation({ build: BUILDS[1], at: 2, controls: { [BUTTON]: BUTTON_SHAPE } }), OWNER);
        assert.deepStrictEqual(prior.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.some(BUILDS[1]));
        assert.deepStrictEqual(returned, [{ _tag: 'Appeared', locator: BUTTON }]);
        assert.deepStrictEqual(restored.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.none());
        const final = observedMap(
            [3, 4, 5].map((minute) => observation({ build: BUILDS[1], at: minute })),
            restored,
        );
        assert.deepStrictEqual(final.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.none());
        const [retired] = final.observe(observation({ build: '23.0.0', at: 6 }), OWNER);
        assert.deepStrictEqual(retired, [{ _tag: 'Retired', locator: BUTTON }]);
    });

    it('forgets a retired control two builds later', () => {
        const initial = observedMap([observation({ controls: { [BUTTON]: BUTTON_SHAPE } })]);
        const [, retired] = initial.observe(observation({ build: BUILDS[1], at: 1 }), OWNER);
        const [, oneLater] = retired.observe(observation({ build: '23.0.0', at: 2 }), OWNER);
        const [, twoLater] = oneLater.observe(observation({ build: '24.0.0', at: 3 }), OWNER);
        assert.deepStrictEqual(oneLater.containers[DOCUMENT]?.controls[BUTTON]?.retired, Option.some(BUILDS[1]));
        const entry = twoLater.containers[DOCUMENT];
        assertDefined(entry);
        assert.isFalse(Record.has(entry.controls, BUTTON));
    });

    it('matches each positional control of a newer build to the nearest overlapping one', () => {
        const layout = (origins: Readonly<Record<string, readonly [number, number]>>) => Record.map(origins, (origin) => [origin, [50, 40]] as const);
        const first = layout({ first: [10, 20] });
        const initial = observedMap([observation({ controls: { first: POSITIONAL }, layout: first }), observation({ at: 1, controls: { first: POSITIONAL, second: POSITIONAL }, layout: { ...first, ...layout({ second: [40, 20] }) } })]);
        const [changes, next] = initial.observe(observation({ build: BUILDS[1], at: 2, controls: { renamedSecond: POSITIONAL, renamedFirst: POSITIONAL }, layout: layout({ renamedSecond: [54, 21], renamedFirst: [32, 22] }) }), OWNER);
        const entry = next.containers[DOCUMENT];
        assertDefined(entry);
        assert.deepStrictEqual(changes, []);
        assert.deepStrictEqual(Record.keys(entry.controls).toSorted(), ['renamedFirst', 'renamedSecond']);
        assert.deepStrictEqual(
            Record.map(entry.controls, (control) => ({ frame: control.frame, ...Struct.pick(control.stats, ['seen', 'first', 'firstBuild', 'lastBuild']) })),
            {
                renamedFirst: {
                    frame: Option.some([
                        [32, 22],
                        [50, 40],
                    ] as const),
                    seen: 3,
                    first: DateTime.makeUnsafe(START),
                    firstBuild: Option.some(BUILDS[0]),
                    lastBuild: Option.some(BUILDS[1]),
                },
                renamedSecond: {
                    frame: Option.some([
                        [54, 21],
                        [50, 40],
                    ] as const),
                    seen: 2,
                    first: DateTime.makeUnsafe(START + 60_000),
                    firstBuild: Option.some(BUILDS[0]),
                    lastBuild: Option.some(BUILDS[1]),
                },
            },
        );
    });

    it.each([
        { name: 'touching edge only', position: [30, 10] },
        { name: 'missing frame', position: null },
        { name: 'different kind', shape: { ...POSITIONAL, kind: 'number' } },
        { name: 'non-positional control', shape: BUTTON_SHAPE },
        { name: 'same-build observation', build: BUILDS[0] },
    ] as const)('matches no positional control across $name', ({ build = BUILDS[1], shape = POSITIONAL, position = [11, 11] }) => {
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
        const layout = Record.fromEntries(Array.fromNullishOr(position).map((origin) => ['renamed', [origin, [20, 20]]] as const));
        const [changes, next] = initial.observe(observation({ build, at: 1, controls: { renamed: shape }, layout }), OWNER);
        assert.deepStrictEqual(changes.filter(Predicate.isTagged('Appeared')), [{ _tag: 'Appeared', locator: 'renamed' }]);
        const entry = next.containers[DOCUMENT];
        assertDefined(entry);
        assert.isTrue(Record.has(entry.controls, 'old'));
        const { renamed } = entry.controls;
        assertDefined(renamed);
        assert.deepStrictEqual(Struct.pick(renamed.stats, ['seen', 'first', 'firstBuild']), { seen: 1, first: DateTime.makeUnsafe(START + 60_000), firstBuild: Option.some(build) });
    });

    it.each([
        { name: 'changed within a build', build: BUILDS[0], options: ['Gamma', 'Delta', 'Epsilon'], expected: { count: 3 } },
        { name: 'changed in a new build', build: BUILDS[1], options: ['Gamma', 'Delta'], expected: ['Gamma', 'Delta'] },
    ])('keeps options as a list until they change within a build: $name', ({ build, options, expected }) => {
        const initial = observedMap([observation({ controls: { [UNITS]: { ...UNIT_CHOICE, options: ['Alpha', 'Beta'] } } })]);
        const [, next] = initial.observe(observation({ build, at: 1, controls: { [UNITS]: { ...UNIT_CHOICE, options } } }), OWNER);
        assert.deepStrictEqual(next.containers[DOCUMENT]?.controls[UNITS]?.options, Option.some(expected));
    });

    it('counts options that once changed within a build in later builds', () => {
        const reads = [observation({ controls: { [UNITS]: { ...UNIT_CHOICE, options: ['Alpha'] } } }), observation({ at: 1, controls: { [UNITS]: { ...UNIT_CHOICE, options: ['Beta', 'Gamma'] } } }), observation({ build: BUILDS[1], at: 2, controls: { [UNITS]: { ...UNIT_CHOICE, options: ['Delta'] } } })];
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
        { text: 'Log Out Alice Doe…', expected: 'Log Out <private>…' },
    ])('redacts the names and the home of the user only as whole words: $text', ({ text, expected }) => {
        const read = observedMap([observation({ title: text })]);
        assert.deepStrictEqual(read.containers[DOCUMENT]?.container.title, Option.some(expected));
    });

    it('stores no name of a person or an open document in any text of a container', () => {
        const read = observedMap([
            observation({
                title: 'draft.canvas — Preview',
                documents: ['/tmp/work/draft.canvas'],
                conditions: [{ _tag: 'value', at: UNITS, value: 'draft' }],
                controls: { [UNITS]: { kind: 'choice', role: 'AXPopUpButton', label: { text: 'Open draft' }, labels: ['draft', 'Units'], section: 'draft.canvas of alice', help: 'Read /tmp/work/draft.canvas in /Users/alice', options: ['draft.canvas', 'drafts'] } },
                values: { [UNITS]: 'draft.canvas' },
            }),
        ]);
        const stored = Schema.encodeSync(Schema.fromJsonString(InterfaceMap.Entry))(Option.getOrThrow(Record.get(read.containers, DOCUMENT)));
        assert.notMatch(stored, /alice|draft(?!s)/v);
        assert.include(stored, '"drafts"');
        assert.deepStrictEqual(read.containers[DOCUMENT]?.controls[UNITS]?.help, Option.some('Read <private> in ~'));
    });

    it('stores no path, URL or file name of any open document, whichever of them a label spells', () => {
        const documents = ['/tmp/work/draft.canvas', 'file:///tmp/work/draft.canvas', '/tmp/work/Blue Harbor.CANVAS', 'file:///tmp/work/Blue%20Harbor.CANVAS', 'https://example.com/Review.PDF'];
        const stored = { 'Open draft': 'Open <private>', 'Blue Harbor in file:///tmp/work/Blue%20Harbor.CANVAS': '<private> in <private>', 'drafts on canvas': 'drafts on canvas', ...Record.fromIterableWith([...documents, 'Review.PDF'], (text) => [text, '<private>']) };
        const controls = Record.fromIterableWith(Record.keys(stored).entries(), ([index, text]) => [String(index), { ...BUTTON_SHAPE, label: { text } }]);
        const entry = observedMap([observation({ documents, controls })]).containers[DOCUMENT];
        assertDefined(entry);
        const encoded = Schema.encodeSync(InterfaceMap.Entry)(entry);
        assert.deepStrictEqual(
            Record.values(encoded.controls).map(({ label }) => label?.text),
            Record.values(stored),
        );
        assert.notMatch(Formatter.formatJson(encoded), /draft(?!s)|Blue(?:%20| )Harbor|Review\.PDF|\/tmp\/work|example\.com/v);
    });

    it('stores text as it is where an account states no name and a document is the root folder', () => {
        const [, map] = InterfaceMap.empty.observe(observation({ documents: ['/'], controls: { [BUTTON]: { ...BUTTON_SHAPE, label: { text: 'Width - Height' } } } }), { username: '', fullName: '', homedir: '' });
        assert.deepStrictEqual(map.containers[DOCUMENT]?.controls[BUTTON]?.label, Option.some({ text: 'Width - Height' }));
    });

    it('keeps a menu and the submenu it opened across a truncated read', () => {
        const menu = observation({ container: MENU, kind: 'menu', controls: { [RECENT]: RECENT_ITEM, [CLOSE]: { ...CLOSE_ITEM, separated: true }, [CLOSE_ALL]: CLOSE_ALL_ITEM } });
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

    it('counts each opening once across interleaved document reports', () => {
        const read = observedMap([observation({ controls: { [NEW]: NEW_ITEM, [BUTTON]: BUTTON_SHAPE } }), observation({ opened: 1 / 60, at: 1 / 60, controls: { [NEW]: NEW_ITEM } }), observation({ opened: 0, at: 3 / 60, controls: { [NEW]: NEW_ITEM } })]);
        const entry = read.containers[DOCUMENT];
        assertDefined(entry);
        assert.deepStrictEqual({ container: entry.container.stats.seen, control: entry.controls[NEW]?.stats.seen, missed: entry.controls[BUTTON]?.stats.absent.openings }, { container: 2, control: 2, missed: 1 });
    });

    it('leaves a container as its newest reading had it when an older one arrives late, and takes two of one instant as they arrive', () => {
        const labeled = (text: string, options: NonNullable<Parameters<typeof observation>[0]>) => observation({ controls: { [BUTTON]: { ...BUTTON_SHAPE, label: { text } } }, ...options });
        const read = observedMap([labeled('New', { at: 2 })]);
        const [changes, late] = read.observe(labeled('Old', { at: 1, build: BUILDS[1], opener: { container: LAYOUT, control: NEW } }), OWNER);
        assert.deepStrictEqual(changes, []);
        assert.strictEqual(late, read);
        const { containers } = observedMap([labeled('Again', { at: 2 }), labeled('Elsewhere', { at: 1, container: LAYOUT })], read);
        assert.deepStrictEqual(
            Record.map(containers, ({ container, controls }) => [controls[BUTTON]?.label, container.stats.seen]),
            { [DOCUMENT]: [Option.some({ text: 'Again' }), 1], [LAYOUT]: [Option.some({ text: 'Elsewhere' }), 1] },
        );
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
                    { _tag: 'Appeared', locator: DIALOG },
                    { _tag: 'Appeared', locator: UNITS },
                    { _tag: 'Appeared', locator: WIDTH },
                ],
                relabeled: [{ _tag: 'Relabeled', locator: UNITS, from: Option.some('Units'), to: Option.some('Unit') }],
                changed: [{ _tag: 'Changed', locator: WIDTH }],
                again: [],
            },
        );
    });
});

describe(InterfaceMap, () => {
    it('serves what it remembers of an application whose bundle states no build', () => {
        const map = observedMap(newDocument.map((read) => Struct.assign(read, { build: Option.none<string>() }))).recordRoute({ address: { container: DIALOG, control: UNITS }, outcome: Result.succeed(Action.StepOutcome.make({ proof: 'accepted', route: { _tag: 'accessibility' } })) });
        assert.deepStrictEqual(map.coverage.containers, { window: 1, dialog: 1 });
        assert.deepStrictEqual(map.route({ container: DIALOG, control: UNITS }), Option.some('accessibility'));
    });

    it('tells apart what it read of a build and what it read since without one, however it goes back to that build', () => {
        const [layout, dialog] = newDocument;
        const address = { container: DIALOG, control: UNITS };
        const proof = Result.succeed(Action.StepOutcome.make({ proof: 'accepted', route: { _tag: 'window', number: 7 } }));
        const later = (read: InterfaceSnapshot, minutes: number, build: Option.Option<string>) => Struct.assign(read, { build, opened: DateTime.add(read.at, { minutes }), at: DateTime.add(read.at, { minutes }) });
        const [, described] = observedMap([observation({ container: MENU, kind: 'menu', controls: { [CLOSE]: CLOSE_ITEM } }), dialog])
            .recordRoute({ address, outcome: proof })
            .rememberOptions(toolbarDescription('Pen Tool', [{ label: 'RECTANGLE_TOOL' }, { label: 'Pen Tool' }]));
        const versioned = described.observePointer(customPointer('draw', 'digest-a'));
        const unversioned = observedMap(
            [layout, dialog].map((read) => later(read, 5, Option.none())),
            versioned,
        );
        const learned = unversioned.recordRoute({ address, outcome: Result.succeed(Action.StepOutcome.make({ proof: 'accepted', route: { _tag: 'accessibility' }, tried: [{ route: 'window', failure: AutomationError.of({ _tag: 'dropRefused' }, 'drop') }] })) });
        const restored = observedMap([later(dialog, 9, Option.some(BUILDS[0]))], learned);
        assert.deepStrictEqual(learned.route(address), Option.some('accessibility'));
        assert.deepStrictEqual(failedRoutes(learned), ['window']);
        assert.deepStrictEqual(failedRoutes(restored), []);
        const shown = (map: InterfaceMap) => ({
            coverage: Struct.omit(map.coverage, ['unopened']),
            labels: Option.map(map.cachedContainers, Struct.get('labels')),
            route: map.route(address),
            tools: map.toolsWithCursor('digest-a'),
            options: optionFacts(map.rememberOptions(toolbarDescription('RECTANGLE_TOOL', [{ label: 'RECTANGLE_TOOL' }, { label: 'PEN_TOOL' }]))[0]).map(Struct.get('label')),
        });
        assert.deepStrictEqual<unknown>(shown(unversioned), { coverage: { containers: { window: 1, dialog: 1 }, earlier: 1 }, labels: Option.some([]), route: Option.none(), tools: Option.none(), options: ['RECTANGLE_TOOL', 'PEN_TOOL'] });
        assert.deepStrictEqual<unknown>(shown(restored), { coverage: { containers: { menu: 1, dialog: 1 }, earlier: 1 }, labels: Option.some(['Close']), route: Option.some('window'), tools: Option.some({ draw: 1 }), options: ['RECTANGLE_TOOL', 'Pen Tool'] });
        assert.deepStrictEqual(restored.application.builds, [BUILDS[0]]);
    });

    it('serves the label learned from a selected option while the source lists it under another', () => {
        const first = new InterfaceMap({ application: { builds: [BUILDS[0]], options: {}, cursors: {} }, containers: {} });
        const [learned, once] = first.rememberOptions(toolbarDescription('Rectangle Tool', [{ label: 'Rectangle Tool' }, { label: 'PEN_TOOL' }]));
        const [description, twice] = once.rememberOptions(toolbarDescription('Pen Tool', [{ label: 'RECTANGLE_TOOL' }, { label: 'Pen Tool' }]));
        assert.deepStrictEqual<unknown>(optionFacts(learned), [{ label: 'Rectangle Tool' }, { label: 'PEN_TOOL' }]);
        assert.deepStrictEqual<unknown>(optionFacts(description), [{ label: 'Rectangle Tool' }, { label: 'Pen Tool' }]);
        const [updated] = new InterfaceMap({ application: { builds: [BUILDS[1], BUILDS[0]], options: twice.application.options, cursors: {} }, containers: {} }).rememberOptions(toolbarDescription('SELECTION_TOOL', [{ label: 'RECTANGLE_TOOL' }, { label: 'PEN_TOOL' }]));
        assert.deepStrictEqual<unknown>(optionFacts(updated), [{ label: 'RECTANGLE_TOOL' }, { label: 'PEN_TOOL' }]);
    });

    it('serves the shortcut and help learned from a selected option listed later by its id alone', () => {
        const pen = { label: 'Pen Tool', shortcut: { key: 'p', modifiers: [] }, help: 'Draw a path' } as const;
        const [, learned] = new InterfaceMap({ application: { builds: [BUILDS[0]], options: {}, cursors: {} }, containers: {} }).rememberOptions(toolbarDescription('Pen Tool', [{ label: 'RECTANGLE_TOOL' }, pen]));
        const [description] = learned.rememberOptions(toolbarDescription('RECTANGLE_TOOL', [{ label: 'RECTANGLE_TOOL' }, { label: 'PEN_TOOL' }]));
        assert.deepStrictEqual<unknown>(optionFacts(description), [{ label: 'RECTANGLE_TOOL' }, pen]);
    });

    it.each([
        { name: 'it already learned', current: 'Pen Tool', pen: 'Pen Tool' },
        { name: 'when none is selected', current: 'SELECTION_TOOL', pen: 'PEN_TOOL' },
    ])('learns nothing from options $name', ({ current, pen }) => {
        const [, learned] = new InterfaceMap({ application: { builds: [BUILDS[0]], options: {}, cursors: {} }, containers: {} }).rememberOptions(toolbarDescription('Pen Tool', [{ label: 'RECTANGLE_TOOL' }, { label: 'Pen Tool' }]));
        assert.strictEqual(learned.rememberOptions(toolbarDescription(current, [{ label: 'RECTANGLE_TOOL' }, { label: pen }]))[1], learned);
    });

    it('starts a write at the route last proven in this build, keeping each route that failed', () => {
        const read = observedMap(newDocument);
        const address = { container: DIALOG, control: UNITS };
        const passed = read.recordRoute({
            address,
            outcome: Result.succeed({
                proof: 'change',
                route: { _tag: 'window', number: 7 },
                inputDelivery: { posted: 2, processReceipt: false, receivedEvent: 1, uncertain: true },
                observationFailure: AutomationError.of({ _tag: 'unansweredMayHaveRun' }, 'receipt'),
                tried: [
                    { route: 'accessibility', failure: AutomationError.of({ _tag: 'reported', code: 'readBack' }, 'value') },
                    { route: 'focused', failure: AutomationError.of({ _tag: 'reported', code: 'readBack' }, 'value') },
                ],
                popUps: [],
                disturbed: [],
            }),
        });
        const failed = passed.recordRoute({ address, outcome: Result.succeed(Action.StepOutcome.make({ proof: 'unanswered', tried: [{ route: 'window', failure: AutomationError.of({ _tag: 'dropRefused' }, 'drop') }] })) });
        const [, dialog] = newDocument;
        const [, rebuilt] = passed.observe(Struct.assign(dialog, { build: Option.some(BUILDS[1]), opened: DateTime.add(dialog.at, { minutes: 5 }), at: DateTime.add(dialog.at, { minutes: 5 }) }), OWNER);
        assert.deepStrictEqual({ unread: read.route(address), passed: passed.route(address), failed: failed.route(address), rebuilt: rebuilt.route(address) }, { unread: Option.none(), passed: Option.some('window'), failed: Option.none(), rebuilt: Option.none() });
        assert.deepStrictEqual({ passed: failedRoutes(passed), failed: failedRoutes(failed) }, { passed: ['accessibility', 'focused'], failed: ['accessibility', 'focused', 'window'] });
        assert.strictEqual(passed.recordRoute({ address, outcome: Result.fail(AutomationError.of({ _tag: 'absent' }, 'gone')) }), passed);
        assert.strictEqual(passed.recordRoute({ address, outcome: Result.succeed(Action.StepOutcome.make({ proof: 'unanswered', tried: [{ route: 'window', failure: AutomationError.of({ _tag: 'unansweredMayHaveRun' }, 'drop') }] })) }), passed);
        assert.strictEqual(passed.recordRoute({ address, outcome: Result.succeed(Action.StepOutcome.make({ proof: 'unanswered', route: { _tag: 'window', number: 7 }, observationFailure: AutomationError.of({ _tag: 'absent' }, 'value') })) }), passed);
    });

    it('does not infer an accessibility or window route from a focused write', () => {
        const address = { container: DIALOG, control: UNITS };
        const focused = observedMap(newDocument).recordRoute({ address, outcome: Result.succeed(Action.StepOutcome.make({ proof: 'change', route: { _tag: 'focused', number: 7 } })) });
        assert.deepStrictEqual(focused.route(address), Option.none());
    });

    it('learns no route from a step that proved nothing', () => {
        const read = observedMap(newDocument);
        const address = { container: DIALOG, control: UNITS };
        const unproven = (
            [
                ['unanswered', 1],
                ['exit', 1],
                ['unchanged', 1],
                ['posted', 1],
                ['delivered', 2],
            ] as const
        ).map(([proof, receivedEvent]) => read.recordRoute({ address, outcome: Result.succeed(Action.StepOutcome.make({ proof, route: { _tag: 'window', number: 7 }, inputDelivery: { posted: 2, processReceipt: proof === 'delivered', receivedEvent, uncertain: proof !== 'delivered' } })) }));
        assert.deepStrictEqual(unproven, Array.replicate(read, unproven.length));
        assert.strictEqual(read.recordRoute({ address, outcome: Result.succeed(Action.StepOutcome.make({ proof: 'change' })) }), read);
    });

    it('counts the tools seen with each custom cursor of the newest build', () => {
        const initial = observedMap([observation({})]);
        const learned = [customPointer('draw', 'digest-a'), customPointer('select', 'digest-a'), customPointer('draw', 'digest-a'), customPointer('select', 'digest-b')].reduce((map, pointer) => map.observePointer(pointer), initial);
        assert.deepStrictEqual(learned.toolsWithCursor('digest-a'), Option.some({ draw: 2, select: 1 }));
        assert.deepStrictEqual(learned.toolsWithCursor('digest-b'), Option.some({ select: 1 }));
        const [, rebuilt] = learned.observe(observation({ build: BUILDS[1] }), OWNER);
        assert.deepStrictEqual(rebuilt.toolsWithCursor('digest-a'), Option.none());
        assert.deepStrictEqual(rebuilt.observePointer(customPointer('select', 'digest-a')).toolsWithCursor('digest-a'), Option.some({ select: 1 }));
    });

    it('counts no system cursor', () => {
        const map = observedMap([observation({})]);
        assert.strictEqual(map.observePointer({ tool: 'draw', cursor: { _tag: 'system', name: 'arrow' } }), map);
    });

    it('counts the containers of the newest build by kind beside each opener it never saw open', () => {
        const [, dialog] = newDocument;
        const [zoom, zoomChoice] = locate({ ...UNIT_CHOICE, label: { text: 'Zoom' } });
        const window = observation({ container: LAYOUT, kind: 'window', controls: { [NEW]: NEW_ITEM, [RECENT]: { ...RECENT_ITEM, opens: SUBMENU }, [zoom]: zoomChoice, [CLOSE]: CLOSE_ITEM } });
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

    it('serves the menu an item opened last, whichever this build first saw under it and whatever another item opened since', () => {
        const opening = (container: string, control: string, at: number, build: string = BUILDS[1]) => observation({ container, kind: 'menu', build, at, opener: { container: LAYOUT, control } });
        const map = observedMap([opening('earlier build', NEW, 9, BUILDS[0]), opening('for text', NEW, 1), opening('for shapes', NEW, 3), opening('for text', RECENT, 5)]);
        assert.deepStrictEqual(
            [NEW, RECENT].map((control) => Option.map(map.menu(control), Struct.get('locator'))),
            [Option.some('for shapes'), Option.some('for text')],
        );
    });

    const [layout] = newDocument;
    const [legacy, legacyItem] = locate({ ...RECENT_ITEM, label: { text: 'Legacy' } });
    const menu = observation({ container: MENU, kind: 'menu', at: 2, opener: { container: LAYOUT, control: NEW }, controls: { [RECENT]: RECENT_ITEM, [CLOSE]: CLOSE_ITEM, [CLOSE_ALL]: { ...RECENT_ITEM, label: { text: 'C1ose A11', source: 'recognized' } }, [legacy]: legacyItem } });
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
        { name: 'both containers of its only build', map: read, expected: { build: Option.some(BUILDS[0]), containers: [LAYOUT, MENU], labels: ['Close', 'Legacy', 'Recent'] } },
        { name: 'a menu read again without its retired item', map: rebuilt, expected: { build: Option.some(BUILDS[1]), containers: [MENU], labels: ['Close', 'Recent'] } },
        { name: 'a newer build whose menu was not read', map: replaced, expected: { build: Option.some(BUILDS[1]), containers: [LAYOUT], labels: [] } },
    ])('knows the containers and Accessibility menu labels of the newest build: $name', ({ map, expected }) => {
        assert.deepStrictEqual(
            Option.map(map.cachedContainers, ({ build, containers, labels }) => ({ build, containers: containers.toSorted(), labels: labels.toSorted() })),
            Option.some({ ...expected, containers: expected.containers.toSorted() }),
        );
    });
});
