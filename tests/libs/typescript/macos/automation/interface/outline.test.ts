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
const locatorOf = (element: Result.Result.Success<ReturnType<InterfaceOutline['resolve']>>['element']) => ('locator' in element ? element.locator : undefined);
const resolveNode = (outline: InterfaceOutline, address: number | string) => Effect.fromResult(outline.resolve(address));

// --- [FIXTURES] ------------------------------------------------------------------------

const stats = (first = '2026-01-01T00:00:00Z') => ({ seen: 1, absent: { openings: 0, chance: 1, last: first }, first, last: first, lastOpened: first });
const remembered = (text: string, first?: string) => ({ kind: 'action', role: 'AXButton', positional: false, label: { text }, stats: stats(first) });

const entry = (title: string, controls: Readonly<Record<string, unknown>>, { openers = [], kind = 'window' }: { readonly openers?: readonly { readonly container: string; readonly control: string }[]; readonly kind?: string } = {}) =>
    decodeEntry({ container: { title, kind, modal: false, readings: [], stats: stats(), openers: openers.map((opener) => ({ ...opener, stats: stats() })) }, controls });

const container = (ref: number, locator: string, options: { readonly title: string; readonly children: readonly InterfaceElement[] }) => InterfaceElement.cases.container.make({ ref, locator, kind: 'window', ...options });
const control = (ref: number, locator: string, { text, ...options }: { readonly text: string } & Partial<typeof InterfaceElement.cases.control.Type>) => InterfaceElement.cases.control.make({ ref, locator, label: { text }, kind: 'action', ...options });
const mapOf = (containers: InterfaceMap['containers']) => new InterfaceMap({ application: InterfaceMap.empty.application, containers });
const index = (elements: readonly InterfaceElement[], map = InterfaceMap.empty) => InterfaceOutline.make({ instance: Instance.fields.instance.make('123@456'), tree: { sequence: 0, elements }, map });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'resolves a path by ordered ancestry and rejects the same leaf without its disambiguating parent',
    Effect.fnUntraced(function* () {
        const outline = index([container(1, 'main', { title: 'Sketchbook', children: [control(2, 'file', { text: 'File:', children: [control(3, 'save', { text: 'Export' })] }), control(4, 'edit', { text: 'Edit', children: [control(5, 'another', { text: 'Export' })] })] })]);
        const node = yield* resolveNode(outline, 'File > Export');
        assert.deepStrictEqual([node.live, locatorOf(node.element), node.path], [true, 'save', Option.some('Sketchbook > File > Export')]);
        const error = yield* Effect.flip(resolveNode(outline, 'Export'));
        assertTrue(Predicate.isTagged(error, 'SearchError'));
        assert.strictEqual(error.reason._tag, 'Ambiguous');
        assert.deepStrictEqual(new Set(error.candidates), new Set(['3 Sketchbook > File > Export', '5 Sketchbook > Edit > Export']));
    }),
);

it.effect(
    'falls back to the owning container when resolving by a control section name',
    Effect.fnUntraced(function* () {
        const outline = index([container(1, 'main', { title: 'Canvas', children: [control(2, 'stroke', { text: 'Width', section: 'Stroke Options' })] })]);
        const node = yield* resolveNode(outline, 'Canvas > Stroke Options');
        assert.deepStrictEqual([node.live, locatorOf(node.element)], [true, 'main']);
    }),
);

it.each([
    { query: 'afe', shape: { text: 'Cafés' } },
    { query: 'strasse', shape: { text: 'Hauptstraße' } },
    { query: 'medium', shape: { text: 'Quality', value: { _tag: 'real', value: 0.5 }, valueDescription: 'Medium' } },
] as const)('finds a control by $query inside $shape', ({ query, shape }) => {
    const outline = index([container(1, 'main', { title: 'Canvas', children: [control(2, 'other', { text: 'Safari' }), control(3, 'wanted', shape)] })]);
    assert.deepStrictEqual(
        outline.find({ query }).map(({ element }) => locatorOf(element)),
        ['wanted'],
    );
});

it.effect(
    'uses exact reference numbers and ranks the live search result before remembered matches',
    Effect.fnUntraced(function* () {
        const outline = index([container(1, 'main', { title: 'Canvas', children: [control(71, 'live', { text: 'Paint', kind: 'action' }), control(72, 'checkbox', { text: 'Paint', kind: 'toggle' })] })], mapOf({ inactive: entry('Gallery', { past: remembered('Paint') }) }));
        const node = yield* resolveNode(outline, 72);
        assert.strictEqual(locatorOf(node.element), 'checkbox');
        assert.deepStrictEqual(
            outline.find({ query: 'Paint', kind: 'action' }).map(({ live, element }) => [live, locatorOf(element)]),
            [
                [true, 'live'],
                [false, 'past'],
            ],
        );
    }),
);

it.effect(
    'keeps the second remembered control with an otherwise identical label path addressable by suffix',
    Effect.fnUntraced(function* () {
        const outline = index([], mapOf({ closed: entry('Gallery', { first: remembered('Paint'), second: remembered('Paint', '2026-01-02T00:00:00Z') }) }));
        const first = yield* resolveNode(outline, 'Gallery > Paint');
        const second = yield* resolveNode(outline, 'Gallery > Paint #2');
        assert.deepStrictEqual([locatorOf(first.element), locatorOf(second.element), second.path], ['first', 'second', Option.some('Gallery > Paint #2')]);
    }),
);

it.effect(
    'returns the ordered live opener chain for a remembered item behind two dialogs',
    Effect.fnUntraced(function* () {
        const main = entry('Canvas', { preferences: remembered('Preferences') });
        const middle = entry('Preferences', { advanced: remembered('Advanced') }, { openers: [{ container: 'main', control: 'preferences' }] });
        const last = entry('Advanced', { palette: remembered('Palette') }, { openers: [{ container: 'middle', control: 'advanced' }] });
        const outline = index([container(1, 'main', { title: 'Canvas', children: [control(11, 'preferences', { text: 'Preferences' })] })], mapOf({ main, middle, last }));
        const target = yield* resolveNode(outline, 'Palette');
        const chain = yield* Effect.fromResult(outline.openers(target));
        assert.deepStrictEqual(
            chain.map(({ element, live }) => [locatorOf(element), live]),
            [
                ['preferences', true],
                ['advanced', false],
            ],
        );
    }),
);

it.prop('opens the way to a remembered control by the nearest of its recorded openers that stands on the screen', { recorded: Schema.Array(Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 5 }))).check(Schema.isMaxLength(4))).check(Schema.isMinLength(5), Schema.isMaxLength(5)) }, ({ recorded }) => {
    const openersOf = (position: number) => Array.dedupe(recorded[position - 1] ?? []);
    const windows = Array.range(0, 5);
    const opening = (from: number) => windows.filter((to) => openersOf(to).includes(from)).map((to) => `${from}-${to}`);
    const map = mapOf(
        Record.fromIterableWith(windows, (position) => [
            `${position}`,
            entry(`Window ${position}`, { ...Record.fromIterableWith(opening(position), (link) => [link, remembered(link)]), ...(position === 5 && { goal: remembered('Goal') }) }, { openers: openersOf(position).map((from) => ({ container: `${from}`, control: `${from}-${position}` })) }),
        ]),
    );
    const firstWindow = container(100, '0', { title: 'Window 0', children: opening(0).map((link, position) => control(position + 1, link, { text: link })) });
    const outline = index([firstWindow], map);
    const chain = outline.openers(Result.getOrThrow(outline.resolve('Goal'))).pipe(Result.map(Array.map(({ element }) => locatorOf(element)?.split('-') ?? [])), Result.getSuccess);
    const links = Graph.directed<number, null>((graph) => {
        windows.forEach((position) => {
            Graph.addNode(graph, position);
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

it.effect(
    'opens the dialog around a remembered menu and leaves the menu to the press of its item',
    Effect.fnUntraced(function* () {
        const outline = index(
            [container(1, 'main', { title: 'Canvas', children: [control(11, 'gear', { text: 'Gear' })] })],
            mapOf({
                main: entry('Canvas', { gear: remembered('Gear') }),
                settings: entry('Settings', { units: remembered('Units') }, { openers: [{ container: 'main', control: 'gear' }] }),
                menu: entry('Units', { inches: remembered('Inches') }, { kind: 'menu', openers: [{ container: 'settings', control: 'units' }] }),
            }),
        );
        const chain = yield* Effect.fromResult(outline.openers(yield* resolveNode(outline, 'Inches')));
        assert.deepStrictEqual(
            chain.map(({ element }) => locatorOf(element)),
            ['gear'],
        );
    }),
);

it.effect(
    'rejects a circular remembered opener chain with no live starting point',
    Effect.fnUntraced(function* () {
        const outline = index([], mapOf({ a: entry('A', { openB: remembered('Open B') }, { openers: [{ container: 'b', control: 'openA' }] }), b: entry('B', { openA: remembered('Open A') }, { openers: [{ container: 'a', control: 'openB' }] }) }));
        const target = yield* resolveNode(outline, 'Open A');
        const error = yield* outline.openers(target).pipe(Effect.fromResult, Effect.flip);
        assertInstanceOf(error, AutomationError);
        assert.strictEqual(error.reason._tag, 'notOpen');
    }),
);

it.effect(
    'refuses an item of a closed menu whose own opener leads nowhere, by whichever way it is reached',
    Effect.fnUntraced(function* () {
        const toPalette = { container: 'menu', control: 'colors' };
        const outline = index(
            [container(1, 'main', { title: 'Canvas', children: [] })],
            mapOf({
                settings: entry('Settings', { units: remembered('Units'), palettes: remembered('Palettes') }),
                menu: entry('Units', { colors: remembered('Colors'), swatches: remembered('Swatches') }, { kind: 'menu', openers: [{ container: 'settings', control: 'units' }] }),
                palette: entry('Palette', { red: remembered('Red') }, { openers: [toPalette, { container: 'menu', control: 'swatches' }] }),
                library: entry('Library', { blue: remembered('Blue') }, { openers: [{ container: 'settings', control: 'units' }, toPalette] }),
            }),
        );
        const refusals = yield* Effect.forEach(['Red', 'Blue'], (name) =>
            resolveNode(outline, name).pipe(
                Effect.flatMap((target) => Effect.fromResult(outline.openers(target))),
                Effect.flip,
            ),
        );
        assert.deepStrictEqual(refusals.map(Struct.get('message')), ['Settings > Units > Colors > Palette > Red not open window Settings', 'Settings > Units > Library > Blue not open window Settings']);
    }),
);

it('looks each opener up once, however many routes reach it', () => {
    const sides = (position: number) => ['left', 'right'].map((side) => `${side}-${position}`);
    const lookups = (length: number) => {
        const map = mapOf(
            Record.fromIterableWith(Array.range(0, length), (position) => [
                `${position}`,
                entry(
                    `Window ${position}`,
                    Record.fromIterableWith(sides(position), (link) => [link, remembered(link)]),
                    {
                        openers: Array.range(0, position)
                            .slice(-2, -1)
                            .flatMap((below) => sides(below).map((link) => ({ container: `${below}`, control: link }))),
                    },
                ),
            ]),
        );
        const outline = index([], map);
        const answering = index([], map);
        const locate = Spy.make((locator: string) => answering.locate(locator));
        Object.assign(outline, { locate }).openers(Result.getOrThrow(outline.resolve(`left-${length}`)));
        return Spy.calls(locate).length;
    };
    assert.deepStrictEqual([lookups(6), lookups(12)], [12, 24]);
});

it.effect(
    'refuses a remembered opener when its locator identifies multiple live controls',
    Effect.fnUntraced(function* () {
        const outline = index(
            [container(1, 'main', { title: 'Canvas', children: [control(11, 'open', { text: 'Tools' }), control(12, 'open', { text: 'More tools' })] })],
            mapOf({ main: entry('Canvas', { open: remembered('Tools') }), next: entry('Tools', { pencil: remembered('Pencil') }, { openers: [{ container: 'main', control: 'open' }] }) }),
        );
        const target = yield* resolveNode(outline, 'Pencil');
        const error = yield* outline.openers(target).pipe(Effect.fromResult, Effect.flip);
        assertTrue(Predicate.isTagged(error, 'SearchError'));
        assert.strictEqual(error.reason._tag, 'Ambiguous');
        assert.deepStrictEqual(new Set(error.candidates), new Set(['Canvas > Tools', 'Canvas > More tools']));
    }),
);

describe('InterfaceOutline.press', () => {
    const outline = index(
        [container(1, 'main', { title: 'Canvas', children: [control(2, 'file', { text: 'File', children: [control(3, 'save', { text: 'Export' })] }), control(11, 'preferences', { text: 'Preferences' })] })],
        mapOf({ main: entry('Canvas', { preferences: remembered('Preferences') }), dialog: entry('Settings', { width: { ...remembered('Width'), routes: [[null, { passed: 'window', failed: [] }]] } }, { openers: [{ container: 'main', control: 'preferences' }] }) }),
    );

    it.effect.each([
        { name: 'a path of what is shown', address: 'File > Export', steps: [{ _tag: 'press', at: 3 }] },
        { name: 'a reference no read holds', address: 999, steps: [{ _tag: 'press', at: 999 }] },
    ] as const)(
        'presses $name without asking the server',
        Effect.fnUntraced(function* ({ address, steps }) {
            assert.deepStrictEqual<unknown>((yield* outline.press(address)).map(Struct.get('step')), steps);
        }),
    );

    it.effect(
        'opens what stands before a remembered control, then presses it by the route that last worked',
        Effect.fnUntraced(function* () {
            const internedLocators = yield* Ref.make<readonly (readonly string[])[]>([]);
            const steps = yield* outline.press('Settings > Width', { intern: (locators) => Ref.update(internedLocators, Array.append(locators)).pipe(Effect.as(HashMap.make(['width', 88]))) });
            assert.deepStrictEqual(steps.map(Struct.get('step')), [
                { _tag: 'press', at: 11 },
                { _tag: 'press', at: 88, from: 'window' },
            ]);
            assert.deepStrictEqual(yield* Ref.get(internedLocators), [['width']]);
            assert.deepStrictEqual(steps.map(Struct.get('proving')), [Option.some({ address: { container: 'main', control: 'preferences' } }), Option.some({ address: { container: 'dialog', control: 'width' } })]);
        }),
    );

    it.effect(
        'refuses a remembered control the server gives no reference',
        Effect.fnUntraced(function* () {
            const error = yield* Effect.flip(outline.press('Settings > Width'));
            assertInstanceOf(error, AutomationError);
            assert.deepStrictEqual([error.reason._tag, error.message], ['absent', 'Settings > Width absent no reference from the server']);
        }),
    );
});

it.effect(
    'keeps an open container a late read shows beneath a parent read again since',
    Effect.fnUntraced(function* () {
        const layers = container(2, 'layers', { title: 'Layers', children: [control(3, 'eye', { text: 'Visibility' })] });
        const first = index([]).merge({ sequence: 5, elements: [container(1, 'main', { title: 'Canvas', children: [] }), layers] }, { _tag: 'application' });
        const newer = first.outline.merge({ sequence: 9, elements: [container(1, 'main', { title: 'Canvas', children: [] })] }, { _tag: 'container', ref: 1 });
        const { accepted, acceptedPointer, outline } = newer.outline.merge({ sequence: 7, elements: [container(1, 'main', { title: 'Canvas', children: [layers] })] }, { _tag: 'application' });
        assert.isFalse(acceptedPointer);
        assert.deepStrictEqual(
            accepted.map(({ ref }) => ref),
            [2],
        );
        const node = yield* resolveNode(outline, 'Layers > Visibility');
        assert.deepStrictEqual([node.live, locatorOf(node.element)], [true, 'eye']);
    }),
);

it.each([{ cause: { _tag: 'application' } }, { cause: { _tag: 'container', ref: 2 } }] as const)('reaches every control once where a read of the $cause._tag turns the nesting of two containers around', ({ cause }) => {
    const eye = control(3, 'eye', { text: 'Visibility' });
    const draw = control(4, 'draw', { text: 'Draw' });
    const outward = container(1, 'main', { title: 'Canvas', children: [draw, container(2, 'layers', { title: 'Layers', children: [eye] })] });
    const inward = container(2, 'layers', { title: 'Layers', children: [eye, container(1, 'main', { title: 'Canvas', children: [draw] })] });
    const first = index([]).merge({ sequence: 5, elements: [outward] }, { _tag: 'application' });
    const { outline } = first.outline.merge({ sequence: 6, elements: [inward] }, cause);
    assert.deepStrictEqual(
        outline.tree.elements.map(({ ref }) => ref),
        [2],
    );
    assert.deepStrictEqual(
        outline.nodes.map(({ element }) => element.ref),
        [2, 3, 1, 4],
    );
});

it.effect(
    'admits from a page read before a close what that close did not name, and keeps the facts of the newest close',
    Effect.fnUntraced(function* () {
        const main = container(1, 'main', { title: 'Canvas', children: [control(2, 'draw', { text: 'Draw' })] });
        const layers = container(3, 'layers', { title: 'Layers', children: [control(4, 'eye', { text: 'Visibility' })] });
        const opened = index([]).merge({ sequence: 5, elements: [main] }, { _tag: 'application' });
        const closed = opened.outline.close({ sequence: 9, ref: 1, facts: ['closed'] });
        const { outline, accepted } = closed.merge({ sequence: 7, elements: [main, layers] }, { _tag: 'application' });
        const paged = outline.close({ sequence: 6, ref: 1, facts: ['closed earlier'] });
        assert.deepStrictEqual(
            paged.narrow(accepted).nodes.map(({ element }) => element.ref),
            [3, 4],
        );
        const refusal = yield* Effect.flip(resolveNode(paged, 2));
        assertInstanceOf(refusal, AutomationError);
        assert.deepStrictEqual([refusal.reason._tag, refusal.values], ['notOpen', ['window Canvas 1', 'closed']]);
    }),
);

it('names a list missing rows as read in part, however many another list of its window holds', () => {
    const rows = (first: number, count: number) => Array.makeBy(count, (row) => control(first + row, `row-${first + row}`, { text: `Row ${row + 1}`, kind: 'row' }));
    const outline = index([container(1, 'main', { title: 'Canvas', children: [control(10, 'layers', { text: 'Layers', kind: 'collection', total: 3, children: rows(11, 1) }), control(20, 'swatches', { text: 'Swatches', kind: 'collection', total: 2, children: rows(21, 4) })] })]);
    assert.deepStrictEqual(
        outline.partialCollections().map(({ ref, total }) => [ref, total]),
        [[10, 3]],
    );
});
