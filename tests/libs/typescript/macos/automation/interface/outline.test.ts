import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf, assertTrue } from '@effect/vitest/utils';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { Array, Effect, Graph, HashMap, Option, Predicate, Record, Ref, Result, Schema, Struct } from 'effect';
import { Spy } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEntry = Schema.decodeUnknownSync(InterfaceMap.Entry);
const locator = (element: Result.Result.Success<ReturnType<InterfaceOutline['resolve']>>['element']) => ('locator' in element ? element.locator : undefined);
const resolved = (held: InterfaceOutline, at: number | string) => Effect.fromResult(held.resolve(at));

// --- [FIXTURES] ------------------------------------------------------------------------

const stats = (first = '2026-01-01T00:00:00Z') => ({ seen: 1, absent: { openings: 0, chance: 1, last: first }, first, last: first, lastOpened: first });
const remembered = (text: string, { first, ...facts }: { readonly first?: string; readonly route?: unknown } = {}) => ({ kind: 'action', role: 'AXButton', positional: false, label: { text }, stats: stats(first), ...facts });
const entry = (title: string, controls: Readonly<Record<string, unknown>>, { openers = [], kind = 'window' }: { readonly openers?: readonly { readonly container: string; readonly control: string }[]; readonly kind?: string } = {}) =>
    decodeEntry({ container: { title, kind, modal: false, readings: [], stats: stats(), openers: openers.map((opener) => ({ ...opener, stats: stats() })) }, controls });
const container = (ref: number, at: string, options: { readonly title: string; readonly children: readonly InterfaceElement[] }) => InterfaceElement.cases.container.make({ ref, locator: at, kind: 'window', ...options });
const control = (ref: number, at: string, { text, ...options }: { readonly text: string } & Partial<typeof InterfaceElement.cases.control.Type>) => InterfaceElement.cases.control.make({ ref, locator: at, label: { text }, kind: 'action', ...options });
const mapOf = (containers: InterfaceMap['containers']) => new InterfaceMap({ application: InterfaceMap.empty.application, containers });
const index = (elements: readonly InterfaceElement[], map = InterfaceMap.empty) => InterfaceOutline.make({ instance: Instance.fields.instance.make('123@456'), tree: { sequence: 0, elements }, map });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('resolves a path by ordered ancestry and rejects the same leaf without its disambiguating parent', () =>
    Effect.gen(function* () {
        const held = index([container(1, 'main', { title: 'Sketchbook', children: [control(2, 'file', { text: 'File:', children: [control(3, 'save', { text: 'Export' })] }), control(4, 'edit', { text: 'Edit', children: [control(5, 'another', { text: 'Export' })] })] })]);
        const chosen = yield* resolved(held, 'File > Export');
        assert.deepStrictEqual([chosen.live, locator(chosen.element), chosen.path], [true, 'save', Option.some('Sketchbook > File > Export')]);
        const error = yield* Effect.flip(resolved(held, 'Export'));
        assertTrue(Predicate.isTagged(error, 'SearchError'));
        assert.strictEqual(error.reason._tag, 'Ambiguous');
        assert.deepStrictEqual(new Set(error.candidates), new Set(['3 Sketchbook > File > Export', '5 Sketchbook > Edit > Export']));
    }),
);

it.effect('falls back to the owning container when resolving by a control section name', () =>
    Effect.gen(function* () {
        const held = index([container(1, 'main', { title: 'Canvas', children: [control(2, 'stroke', { text: 'Width', section: 'Stroke Options' })] })]);
        const chosen = yield* resolved(held, 'Canvas > Stroke Options');
        assert.deepStrictEqual([chosen.live, locator(chosen.element)], [true, 'main']);
    }),
);

it.each([
    { query: 'afe', shape: { text: 'Cafés' } },
    { query: 'strasse', shape: { text: 'Hauptstraße' } },
    { query: 'medium', shape: { text: 'Quality', value: { _tag: 'real', value: 0.5 }, valueDescription: 'Medium' } },
] as const)('finds a control by $query inside $shape', ({ query, shape }) => {
    const held = index([container(1, 'main', { title: 'Canvas', children: [control(2, 'other', { text: 'Safari' }), control(3, 'wanted', shape)] })]);
    assert.deepStrictEqual(
        held.find({ query }).map(({ element }) => locator(element)),
        ['wanted'],
    );
});

it.effect('uses exact reference numbers and ranks the live search result before remembered matches', () =>
    Effect.gen(function* () {
        const held = index([container(1, 'main', { title: 'Canvas', children: [control(71, 'live', { text: 'Paint', kind: 'action' }), control(72, 'checkbox', { text: 'Paint', kind: 'toggle' })] })], mapOf({ inactive: entry('Gallery', { past: remembered('Paint') }) }));
        const chosen = yield* resolved(held, 72);
        assert.strictEqual(locator(chosen.element), 'checkbox');
        assert.deepStrictEqual(
            held.find({ query: 'Paint', kind: 'action' }).map(({ live, element }) => [live, locator(element)]),
            [
                [true, 'live'],
                [false, 'past'],
            ],
        );
    }),
);

it.effect('keeps the second remembered control with an otherwise identical label path addressable by suffix', () =>
    Effect.gen(function* () {
        const held = index([], mapOf({ closed: entry('Gallery', { first: remembered('Paint'), second: remembered('Paint', { first: '2026-01-02T00:00:00Z' }) }) }));
        const first = yield* resolved(held, 'Gallery > Paint');
        const second = yield* resolved(held, 'Gallery > Paint #2');
        assert.deepStrictEqual([locator(first.element), locator(second.element), second.path], ['first', 'second', Option.some('Gallery > Paint #2')]);
    }),
);

it.effect('returns the ordered live opener chain for a remembered item behind two dialogs', () =>
    Effect.gen(function* () {
        const main = entry('Canvas', { preferences: remembered('Preferences') });
        const middle = entry('Preferences', { advanced: remembered('Advanced') }, { openers: [{ container: 'main', control: 'preferences' }] });
        const last = entry('Advanced', { palette: remembered('Palette') }, { openers: [{ container: 'middle', control: 'advanced' }] });
        const held = index([container(1, 'main', { title: 'Canvas', children: [control(11, 'preferences', { text: 'Preferences' })] })], mapOf({ main, middle, last }));
        const wanted = yield* resolved(held, 'Palette');
        const chain = yield* Effect.fromResult(held.openers(wanted));
        assert.deepStrictEqual(
            chain.map(({ element, live }) => [locator(element), live]),
            [
                ['preferences', true],
                ['advanced', false],
            ],
        );
    }),
);

it.prop('opens the way to a remembered control by the nearest of its recorded openers that stands on the screen', { recorded: Schema.Array(Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 5 }))).check(Schema.isMaxLength(4))).check(Schema.isMinLength(5), Schema.isMaxLength(5)) }, ({ recorded }) => {
    const openersOf = (at: number) => Array.dedupe(recorded[at - 1] ?? []);
    const windows = Array.range(0, 5);
    const opening = (from: number) => windows.filter((to) => openersOf(to).includes(from)).map((to) => `${from}-${to}`);
    const map = mapOf(
        Record.fromIterableWith(windows, (at) => [`${at}`, entry(`Window ${at}`, { ...Record.fromIterableWith(opening(at), (link) => [link, remembered(link)]), ...(at === 5 && { goal: remembered('Goal') }) }, { openers: openersOf(at).map((from) => ({ container: `${from}`, control: `${from}-${at}` })) })]),
    );
    const shown = container(100, '0', { title: 'Window 0', children: opening(0).map((link, at) => control(at + 1, link, { text: link })) });
    const held = index([shown], map);
    const chain = held.openers(Result.getOrThrow(held.resolve('Goal'))).pipe(Result.map(Array.map(({ element }) => locator(element)?.split('-') ?? [])), Result.getSuccess);

    const links = Graph.directed<number, null>((graph) => {
        windows.forEach((at) => {
            Graph.addNode(graph, at);
        });
        windows
            .flatMap((to) => openersOf(to).map((from) => [from, to] as const))
            .forEach(([from, to]) => {
                Graph.addEdge(graph, from, to, null);
            });
    });
    const distance = Option.fromUndefinedOr(Graph.unweightedDistances(links, 0).get(5));
    assert.deepStrictEqual(Option.map(chain, Array.length), distance);
    const walked = Option.getOrElse(chain, Array.empty<readonly string[]>);
    assert.deepStrictEqual(
        walked.map(([from]) => from),
        ['0', ...walked.map(([, to]) => to)].slice(0, walked.length),
    );
    assert.deepStrictEqual(
        walked.slice(-1).map(([, to]) => to),
        walked.slice(-1).map(() => '5'),
    );
});

it.effect('opens the dialog around a remembered menu and leaves the menu to the press of its item', () =>
    Effect.gen(function* () {
        const held = index(
            [container(1, 'main', { title: 'Canvas', children: [control(11, 'gear', { text: 'Gear' })] })],
            mapOf({
                main: entry('Canvas', { gear: remembered('Gear') }),
                settings: entry('Settings', { units: remembered('Units') }, { openers: [{ container: 'main', control: 'gear' }] }),
                menu: entry('Units', { inches: remembered('Inches') }, { kind: 'menu', openers: [{ container: 'settings', control: 'units' }] }),
            }),
        );
        const chain = yield* Effect.fromResult(held.openers(yield* resolved(held, 'Inches')));
        assert.deepStrictEqual(
            chain.map(({ element }) => locator(element)),
            ['gear'],
        );
    }),
);

it.effect('rejects a circular remembered opener chain with no live starting point', () =>
    Effect.gen(function* () {
        const held = index([], mapOf({ a: entry('A', { openB: remembered('Open B') }, { openers: [{ container: 'b', control: 'openA' }] }), b: entry('B', { openA: remembered('Open A') }, { openers: [{ container: 'a', control: 'openB' }] }) }));
        const wanted = yield* resolved(held, 'Open A');
        const refused = yield* held.openers(wanted).pipe(Effect.fromResult, Effect.flip);
        assertInstanceOf(refused, AutomationError);
        assert.strictEqual(refused.reason._tag, 'notOpen');
    }),
);

it.effect('refuses an item of a closed menu whose own opener leads nowhere, by whichever way it is reached', () =>
    Effect.gen(function* () {
        const toPalette = { container: 'menu', control: 'colors' };
        const held = index(
            [container(1, 'main', { title: 'Canvas', children: [] })],
            mapOf({
                settings: entry('Settings', { units: remembered('Units'), palettes: remembered('Palettes') }),
                menu: entry('Units', { colors: remembered('Colors'), swatches: remembered('Swatches') }, { kind: 'menu', openers: [{ container: 'settings', control: 'units' }] }),
                palette: entry('Palette', { red: remembered('Red') }, { openers: [toPalette, { container: 'menu', control: 'swatches' }] }),
                library: entry('Library', { blue: remembered('Blue') }, { openers: [{ container: 'settings', control: 'units' }, toPalette] }),
            }),
        );
        const refusals = yield* Effect.forEach(['Red', 'Blue'], (at) =>
            resolved(held, at).pipe(
                Effect.flatMap((wanted) => Effect.fromResult(held.openers(wanted))),
                Effect.flip,
            ),
        );
        assert.deepStrictEqual(refusals.map(Struct.get('message')), ['Settings > Units > Colors > Palette > Red not open window Settings', 'Settings > Units > Library > Blue not open window Settings']);
    }),
);

it('looks each opener up once, however many routes reach it', () => {
    const sides = (at: number) => ['left', 'right'].map((side) => `${side}-${at}`);
    const lookups = (length: number) => {
        const map = mapOf(
            Record.fromIterableWith(Array.range(0, length), (at) => [
                `${at}`,
                entry(
                    `Window ${at}`,
                    Record.fromIterableWith(sides(at), (link) => [link, remembered(link)]),
                    {
                        openers: Array.range(0, at)
                            .slice(-2, -1)
                            .flatMap((below) => sides(below).map((link) => ({ container: `${below}`, control: link }))),
                    },
                ),
            ]),
        );
        const held = index([], map);
        const answering = index([], map);
        const locate = Spy.make((at: string) => answering.locate(at));
        Object.assign(held, { locate }).openers(Result.getOrThrow(held.resolve(`left-${length}`)));
        return Spy.calls(locate).length;
    };
    assert.deepStrictEqual([lookups(6), lookups(12)], [12, 24]);
});

it.effect('refuses a remembered opener when its locator identifies multiple live controls', () =>
    Effect.gen(function* () {
        const held = index(
            [container(1, 'main', { title: 'Canvas', children: [control(11, 'open', { text: 'Tools' }), control(12, 'open', { text: 'More tools' })] })],
            mapOf({ main: entry('Canvas', { open: remembered('Tools') }), next: entry('Tools', { pencil: remembered('Pencil') }, { openers: [{ container: 'main', control: 'open' }] }) }),
        );
        const wanted = yield* resolved(held, 'Pencil');
        const error = yield* held.openers(wanted).pipe(Effect.fromResult, Effect.flip);
        assertTrue(Predicate.isTagged(error, 'SearchError'));
        assert.strictEqual(error.reason._tag, 'Ambiguous');
        assert.deepStrictEqual(new Set(error.candidates), new Set(['Canvas > Tools', 'Canvas > More tools']));
    }),
);

describe('InterfaceOutline.press', () => {
    const held = index(
        [container(1, 'main', { title: 'Canvas', children: [control(2, 'file', { text: 'File', children: [control(3, 'save', { text: 'Export' })] }), control(11, 'preferences', { text: 'Preferences' })] })],
        mapOf({ main: entry('Canvas', { preferences: remembered('Preferences') }), dialog: entry('Settings', { width: remembered('Width', { route: { passed: 'window', failed: [] } }) }, { openers: [{ container: 'main', control: 'preferences' }] }) }),
    );
    const refused = (failure: unknown) => {
        assertInstanceOf(failure, AutomationError);
        return [failure.reason._tag, failure.message];
    };

    it.effect.each([
        { name: 'a path of what is shown', at: 'File > Export', steps: [{ _tag: 'press', at: 3 }] },
        { name: 'a reference no read holds', at: 999, steps: [{ _tag: 'press', at: 999 }] },
    ] as const)(
        'presses $name without asking the server',
        Effect.fnUntraced(function* ({ at, steps }) {
            assert.deepStrictEqual<unknown>((yield* held.press(at)).map(Struct.get('step')), steps);
        }),
    );

    it.effect(
        'opens what stands before a remembered control, then presses it by the route that last worked',
        Effect.fnUntraced(function* () {
            const asked = yield* Ref.make<readonly (readonly string[])[]>([]);
            const steps = yield* held.press('Settings > Width', { to: '12 mm', intern: (locators) => Ref.update(asked, Array.append(locators)).pipe(Effect.as(HashMap.make(['width', 88]))) });
            assert.deepStrictEqual(steps.map(Struct.get('step')), [
                { _tag: 'press', at: 11 },
                { _tag: 'press', at: 88, to: '12 mm', from: 'window' },
            ]);
            assert.deepStrictEqual(yield* Ref.get(asked), [['width']]);
            assert.deepStrictEqual(steps.map(Struct.get('proving')), [Option.some({ at: { container: 'main', control: 'preferences' }, from: 'accessibility' }), Option.some({ at: { container: 'dialog', control: 'width' }, from: 'window' })]);
        }),
    );

    it.effect(
        'refuses a remembered control the server gives no reference',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(refused(yield* Effect.flip(held.press('Settings > Width'))), ['absent', 'Settings > Width absent no reference from the server']);
        }),
    );
});

it.effect('keeps an open container a late read shows beneath a parent read again since', () =>
    Effect.gen(function* () {
        const layers = container(2, 'layers', { title: 'Layers', children: [control(3, 'eye', { text: 'Visibility' })] });
        const first = index([]).merge({ sequence: 5, elements: [container(1, 'main', { title: 'Canvas', children: [] }), layers] }, { _tag: 'application' });
        const newer = first.merge({ sequence: 9, elements: [container(1, 'main', { title: 'Canvas', children: [] })] }, { _tag: 'container', ref: 1 });
        const late = newer.merge({ sequence: 7, elements: [container(1, 'main', { title: 'Canvas', children: [layers] })] }, { _tag: 'application' });
        const found = yield* resolved(late, 'Layers > Visibility');
        assert.deepStrictEqual([found.live, locator(found.element)], [true, 'eye']);
    }),
);
