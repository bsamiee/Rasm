import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { TextAttributes } from '@opentui/core';
import { MouseButtons } from '@opentui/core/testing';
import { TuiList } from '@rasm/tui/widgets/list';
import { Array, Effect, Match, Number, Schema } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Locator } from 'effect/ui/testing';
import { TestApp } from '#/test-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const RESULTS = [
    { id: 'a', label: 'Amber stone' },
    { id: 'b', label: 'Bronze clay', disabled: true },
    { id: 'c', label: 'Cobalt glass' },
] as const;

const STOCK = Array.makeBy(30, (index) => ({ id: `row-${index}`, label: `${['Amber', 'Bronze', 'Cobalt'][index % 3]} ${index.toString().padStart(2, '0')}`, disabled: index % 7 === 3 }));

const between = (minimum: number, maximum: number) => Schema.Int.check(Schema.isBetween({ minimum, maximum }));

const Step = Schema.TaggedUnion({
    Loaded: { from: between(0, 12), count: between(0, 18) },
    Pressed: { key: Schema.Literals(['down', 'up', 'pagedown', 'pageup', 'ctrl+home', 'ctrl+end']) },
    Searched: { query: Schema.Literals(['', 'amber', 'cobalt 1', 'zinc']) },
    Resized: { height: between(4, 14) },
    Turned: { direction: Schema.Literals(['up', 'down']) },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const followRow = Effect.fnUntraced(function* ({ steps }: { readonly steps: readonly (typeof Step.Type)[] }) {
    const { root, rows, setup, act, press, type, emitted } = yield* TestApp.rendered(TuiList, { items: STOCK.slice(0, 18), filter: {} }, { width: 40, height: 9, theme: {} });
    const shown = ({ items, query }: { readonly items: readonly (typeof STOCK)[number][]; readonly query: string }) => items.filter(({ label }) => query.split(' ').every((word) => label.toLowerCase().includes(word)));
    const drawnRows = Effect.map(rows, () =>
        setup.captureSpans().lines.flatMap(({ spans }) => Array.fromNullishOr(/(?:Amber|Bronze|Cobalt) \d\d/v.exec(spans.map(({ text }) => text).join(''))).map(([label]) => ({ label, lit: spans.some(({ attributes, text }) => (attributes & TextAttributes.INVERSE) !== 0 && text.includes(label.slice(0, 5))) }))),
    );
    const run = Match.type<typeof Step.Type>().pipe(
        Match.tagsExhaustive({
            Loaded: ({ from, count }) => Effect.sync(() => root.setProps({ items: STOCK.slice(from, from + count), filter: {} })),
            Pressed: ({ key }) => press(key),
            Searched: ({ query }) => press('ctrl+u').pipe(Effect.andThen(type(query))),
            Resized: ({ height }) => act(() => setup.resize(40, height)),
            Turned: ({ direction }) => act(() => setup.mockMouse.scroll(5, 3, direction)),
        }),
    );
    const last = yield* Effect.reduce(
        steps,
        () => ({ items: STOCK.slice(0, 18), query: '', height: 9, index: 0, followed: true }),
        (before, step) =>
            Effect.gen(function* () {
                yield* run(step);
                const room = before.height - 3;
                const after = Match.value(step).pipe(
                    Match.tagsExhaustive({
                        Loaded: ({ from, count }) => {
                            const items = STOCK.slice(from, from + count);
                            const kept = shown({ ...before, items }).findIndex(({ id }) => id === shown(before)[before.index]?.id);
                            return { ...before, items, index: kept === -1 ? before.index : kept, followed: false };
                        },
                        Pressed: ({ key }) => ({ ...before, followed: true, index: { down: before.index + 1, up: before.index - 1, pagedown: before.index + room, pageup: before.index - room, 'ctrl+home': 0, 'ctrl+end': Infinity }[key] }),
                        Searched: ({ query }) => (query === '' && before.query === '' ? before : { ...before, query, index: 0, followed: true }),
                        Resized: ({ height }) => (height === before.height ? before : { ...before, height, followed: true }),
                        Turned: () => ({ ...before, followed: false }),
                    }),
                );
                const matching = shown(after).map(({ label }) => label);
                const index = Number.clamp(after.index, { minimum: 0, maximum: Math.max(0, matching.length - 1) });
                const drawn = yield* drawnRows;
                const top = Math.max(0, matching.indexOf(drawn[0]?.label ?? ''));
                const window = matching.slice(top, top + after.height - 3);
                assert.deepStrictEqual(
                    drawn,
                    window.map((label) => ({ label, lit: label === matching[index] })),
                );
                assert.strictEqual(window.length, Math.min(matching.length, after.height - 3));
                assert.isTrue(!after.followed || matching.length === 0 || window.includes(matching[index] ?? ''), 'the lit row is in view');
                assert.deepStrictEqual(
                    emitted()
                        .filter((event) => event._tag === 'Highlighted')
                        .slice(-1)
                        .map(({ item }) => item?.label),
                    [matching[index]],
                );
                return { ...after, index };
            }),
    );
    yield* press('return');
    assert.deepStrictEqual(
        emitted().filter((event) => event._tag === 'Activated'),
        shown(last)
            .slice(last.index, last.index + 1)
            .filter(({ disabled }) => !disabled)
            .map((item) => TuiList.events.make({ _tag: 'Activated', item, index: last.index })),
    );
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('List', () => {
    it.live.each([
        { name: 'leaves a scrolled view where it is through a search that stays empty', steps: [Step.cases.Turned.make({ direction: 'down' }), Step.cases.Searched.make({ query: '' })] },
        { name: 'leaves a scrolled view where it is through a resize to the size it has', steps: [Step.cases.Resized.make({ height: 8 }), Step.cases.Turned.make({ direction: 'down' }), Step.cases.Resized.make({ height: 8 })] },
        { name: 'keeps its row through a reload after a search that starts with that row', steps: [Step.cases.Loaded.make({ from: 3, count: 16 }), Step.cases.Searched.make({ query: 'amber' }), Step.cases.Loaded.make({ from: 0, count: 4 })] },
        { name: 'lights the row nearest the place its row had last, as a reload moved that row and the next dropped it', steps: [Step.cases.Loaded.make({ from: 10, count: 2 }), Step.cases.Loaded.make({ from: 4, count: 7 }), Step.cases.Loaded.make({ from: 0, count: 3 })] },
    ])('$name', followRow);

    it.live.prop('keeps its row lit and its rows filled while items, search and size change', { steps: Schema.Array(Step).check(Schema.isMaxLength(12)) }, followRow, { arbitrary: { runs: 40 } });

    it.live.each([
        {
            name: 'lights a row, then activates the lit one',
            props: {},
            events: [
                { _tag: 'Highlighted', item: RESULTS[2], index: 2 },
                { _tag: 'Activated', item: RESULTS[2], index: 2 },
            ],
        },
        {
            name: 'activates at once where one click answers',
            props: { singleClickActivate: true },
            events: [
                { _tag: 'Activated', item: RESULTS[2], index: 2 },
                { _tag: 'Highlighted', item: RESULTS[2], index: 2 },
                { _tag: 'Activated', item: RESULTS[2], index: 2 },
            ],
        },
        {
            name: 'selects and deselects where several can be chosen',
            props: { singleClickActivate: true, multiple: true },
            events: [
                { _tag: 'Selected', ids: ['c'] },
                { _tag: 'Highlighted', item: RESULTS[2], index: 2 },
                { _tag: 'Selected', ids: [] },
            ],
        },
    ] as const)(
        'under clicks $name, and takes neither a disabled row, another button nor a release elsewhere',
        Effect.fnUntraced(function* ({ props, events }) {
            const { click, find, act, setup, emitted } = yield* TestApp.rendered(TuiList, { items: RESULTS, initial: { highlighted: 'b' }, ...props }, { width: 40, height: 6 });
            const [target] = yield* find('Cobalt');
            assert.isDefined(target);
            yield* click('Bronze');
            yield* click('Cobalt', MouseButtons.RIGHT);
            yield* act(() => setup.mockMouse.drag(target.x, target.y - 2, target.x, target.y));
            const before = emitted();
            yield* click('Cobalt');
            yield* click('Cobalt');
            assert.deepStrictEqual(before, [TuiList.events.make({ _tag: 'Highlighted', item: RESULTS[1], index: 1 })]);
            assert.deepStrictEqual(
                emitted().slice(before.length),
                events.map((event) => TuiList.events.make(event)),
            );
        }),
    );

    it.live(
        'selects and copies rows by keys while its search has the keyboard, leaving the keys of the editor to it',
        Effect.fnUntraced(function* () {
            const { press, type, rows, emitted, copied } = yield* TestApp.rendered(TuiList, { items: RESULTS, multiple: true, filter: {} }, { width: 40, height: 8 });
            yield* type('bc');
            yield* press('home delete end backspace');
            assert.notInclude((yield* rows)[1], 'b');
            yield* press('ctrl+t down ctrl+t down ctrl+y');
            assert.strictEqual(copied(), 'Amber stone');
            yield* press('ctrl+t ctrl+y');
            assert.strictEqual(copied(), 'Amber stone\nCobalt glass');
            yield* press('ctrl+home ctrl+t down ctrl+t ctrl+end ctrl+t up ctrl+y');
            assert.strictEqual(copied(), 'Bronze clay');
            assert.deepStrictEqual(
                emitted().flatMap((event) => (event._tag === 'Selected' ? [event.ids] : [])),
                [['a'], ['a', 'c'], ['c'], []],
            );
        }),
    );

    it.live(
        'asks its caller for a move, a search and a mark where the caller holds the state',
        Effect.fnUntraced(function* () {
            const state = { highlighted: 'a', query: '', selected: ['c'] };
            const { root, press, type, frame, emitted } = yield* TestApp.rendered(TuiList, { items: RESULTS, multiple: true, filter: {}, state }, { width: 40, height: 8 });
            yield* press('down down ctrl+t');
            const held = yield* frame;
            assert.deepStrictEqual(emitted(), [TuiList.events.make({ _tag: 'Highlighted', item: RESULTS[1], index: 1 }), TuiList.events.make({ _tag: 'Highlighted', item: RESULTS[1], index: 1 }), TuiList.events.make({ _tag: 'Selected', ids: ['c', 'a'] })]);
            root.setProps({ items: RESULTS, multiple: true, filter: {}, state: { ...state, highlighted: 'c' } });
            assert.include(yield* frame, '3/3');
            assert.include(held, '1/3');
            yield* type('x');
            assert.deepStrictEqual(emitted().slice(-1), [TuiList.events.make({ _tag: 'Queried', query: 'x' })]);
            assert.include(yield* frame, 'Amber stone');
        }),
    );

    it.effect(
        'ranks a label match above a detail match, across fields and without negated words',
        Effect.fnUntraced(function* () {
            const detailed = [
                { id: 'detail', label: 'Settings', detail: 'Cobalt theme' },
                { id: 'label', label: 'Cobalt studio', detail: 'Workspace theme' },
                { id: 'excluded', label: 'Cobalt draft', detail: 'Temporary' },
            ] as const;
            const { root } = yield* TestApp.headless(OpenTuiPlay.make(TuiList, { items: detailed, filter: { placeholder: 'Search' } }));
            root.root.send({ _tag: 'Resized', height: 4 });
            yield* root.expect(Locator.text('Settings')).toExist();
            yield* root.type('cobalt theme -draft');
            assert.deepStrictEqual(root.root.all(Locator.tag('span')).map(Locator.textOf), ['Cobalt', 'theme', 'Cobalt', 'theme']);
            assert.deepStrictEqual(root.root.emitted.filter((event) => event._tag === 'Highlighted').slice(-1), [TuiList.events.make({ _tag: 'Highlighted', item: detailed[1], index: 0 })]);
        }),
    );

    it.effect(
        'matches across the cells of a row and highlights each where it is',
        Effect.fnUntraced(function* () {
            const rows = [
                { id: 'row-a', label: 'Primary', cells: ['Cobalt', 'v4.2', 'Ready'] },
                { id: 'row-b', label: 'Secondary', cells: ['Amber', 'v1.0', 'Paused'] },
                { id: 'row-c', label: 'Cobalt fallback' },
            ] as const;
            const { root } = yield* TestApp.headless(OpenTuiPlay.make(TuiList, { items: rows, columns: [{ title: 'Name' }, { title: 'Name' }, { title: 'Status' }], filter: {} }));
            root.root.send({ _tag: 'Resized', height: 4 });
            yield* root.expect(Locator.text('Cobalt fallback')).toExist();
            yield* root.type('cobalt ready');
            yield* root.expect(Locator.text('Amber')).toBeAbsent();
            assert.deepStrictEqual(root.root.all(Locator.tag('span')).map(Locator.textOf), ['Cobalt', 'Ready']);
        }),
    );

    it.live.each([
        { name: 'a first load', items: AsyncResult.initial(true), shown: ['Loading'] },
        { name: 'a reload', items: AsyncResult.success(RESULTS, { waiting: true }), shown: ['Amber stone', 'Loading'] },
        { name: 'a failure', items: AsyncResult.fail('Backend offline'), shown: ['Backend offline'] },
        { name: 'no items', items: [], shown: ['No materials'] },
    ] as const)(
        'tells $name apart from the others',
        Effect.fnUntraced(function* ({ items, shown }) {
            const { frame } = yield* TestApp.rendered(TuiList, { items, empty: 'No materials', loading: 'Loading' }, { width: 40, height: 8 });
            const drawn = yield* frame;
            assert.deepStrictEqual(
                ['Amber stone', 'Loading', 'Backend offline', 'No materials'].filter((text) => drawn.includes(text)),
                [...shown],
            );
        }),
    );

    it.live.each([{ framed: true }, { framed: false }])(
        'writes its title and position with framed $framed, its title brighter with focus',
        Effect.fnUntraced(function* ({ framed }) {
            const titled = Effect.fnUntraced(function* (focused: boolean) {
                const { rows, setup } = yield* TestApp.rendered(TuiList, { items: RESULTS, title: 'Materials', framed, focused }, { width: 40, height: 8 });
                const drawn = yield* rows;
                return { title: drawn.findIndex((row) => row.includes('Materials')), position: drawn.some((row) => row.includes('1/3')), color: setup.captureSpans().lines.flatMap(({ spans }) => spans.filter(({ text }) => text.includes('Materials')).map(({ fg }) => fg.toInts())) };
            });
            const lit = yield* titled(true);
            const dim = yield* titled(false);
            assert.deepStrictEqual([lit.title, lit.position, lit.color.length, dim.color.length], [0, true, 1, 1]);
            assert.notDeepEqual(lit.color, dim.color);
        }),
    );
});
