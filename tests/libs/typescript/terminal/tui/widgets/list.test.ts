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
    const filterItems = ({ items, query }: { readonly items: readonly (typeof STOCK)[number][]; readonly query: string }) => items.filter(({ label }) => query.split(' ').every((word) => label.toLowerCase().includes(word)));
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
    const finalState = yield* Effect.reduce(
        steps,
        () => ({ items: STOCK.slice(0, 18), query: '', height: 9, index: 0, followed: true }),
        (state, step) =>
            Effect.gen(function* () {
                yield* run(step);
                const room = state.height - 3;
                const nextState = Match.value(step).pipe(
                    Match.tagsExhaustive({
                        Loaded: ({ from, count }) => {
                            const items = STOCK.slice(from, from + count);
                            const keptIndex = filterItems({ ...state, items }).findIndex(({ id }) => id === filterItems(state)[state.index]?.id);
                            return { ...state, items, index: keptIndex === -1 ? state.index : keptIndex, followed: false };
                        },
                        Pressed: ({ key }) => ({ ...state, followed: true, index: { down: state.index + 1, up: state.index - 1, pagedown: state.index + room, pageup: state.index - room, 'ctrl+home': 0, 'ctrl+end': Infinity }[key] }),
                        Searched: ({ query }) => (query === '' && state.query === '' ? state : { ...state, query, index: 0, followed: true }),
                        Resized: ({ height }) => (height === state.height ? state : { ...state, height, followed: true }),
                        Turned: () => ({ ...state, followed: false }),
                    }),
                );
                const matchingLabels = filterItems(nextState).map(({ label }) => label);
                const index = Number.clamp(nextState.index, { minimum: 0, maximum: Math.max(0, matchingLabels.length - 1) });
                const currentRows = yield* drawnRows;
                const top = Math.max(0, matchingLabels.indexOf(currentRows[0]?.label ?? ''));
                const visibleLabels = matchingLabels.slice(top, top + nextState.height - 3);
                assert.deepStrictEqual(
                    currentRows,
                    visibleLabels.map((label) => ({ label, lit: label === matchingLabels[index] })),
                );
                assert.strictEqual(visibleLabels.length, Math.min(matchingLabels.length, nextState.height - 3));
                assert.isTrue(!nextState.followed || matchingLabels.length === 0 || visibleLabels.includes(matchingLabels[index] ?? ''), 'the lit row is in view');
                assert.deepStrictEqual(
                    emitted()
                        .filter((event) => event._tag === 'Highlighted')
                        .slice(-1)
                        .map(({ item }) => item?.label),
                    [matchingLabels[index]],
                );
                return { ...nextState, index };
            }),
    );
    yield* press('return');
    assert.deepStrictEqual(
        emitted().filter((event) => event._tag === 'Activated'),
        filterItems(finalState)
            .slice(finalState.index, finalState.index + 1)
            .filter(({ disabled }) => !disabled)
            .map((item) => TuiList.events.make({ _tag: 'Activated', item, index: finalState.index })),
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
            const initialEvents = emitted();
            yield* click('Cobalt');
            yield* click('Cobalt');
            assert.deepStrictEqual(initialEvents, [TuiList.events.make({ _tag: 'Highlighted', item: RESULTS[1], index: 1 })]);
            assert.deepStrictEqual(
                emitted().slice(initialEvents.length),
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
            const controlledFrame = yield* frame;
            assert.deepStrictEqual(emitted(), [TuiList.events.make({ _tag: 'Highlighted', item: RESULTS[1], index: 1 }), TuiList.events.make({ _tag: 'Highlighted', item: RESULTS[1], index: 1 }), TuiList.events.make({ _tag: 'Selected', ids: ['c', 'a'] })]);
            root.setProps({ items: RESULTS, multiple: true, filter: {}, state: { ...state, highlighted: 'c' } });
            assert.include(yield* frame, '3/3');
            assert.include(controlledFrame, '1/3');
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
        { name: 'a first load', items: AsyncResult.initial(true), expectedTexts: ['Loading'] },
        { name: 'a reload', items: AsyncResult.success(RESULTS, { waiting: true }), expectedTexts: ['Amber stone', 'Loading'] },
        { name: 'a failure', items: AsyncResult.fail('Backend offline'), expectedTexts: ['Backend offline'] },
        { name: 'no items', items: [], expectedTexts: ['No materials'] },
    ] as const)(
        'tells $name apart from the others',
        Effect.fnUntraced(function* ({ items, expectedTexts }) {
            const { frame } = yield* TestApp.rendered(TuiList, { items, empty: 'No materials', loading: 'Loading' }, { width: 40, height: 8 });
            const currentFrame = yield* frame;
            assert.deepStrictEqual(
                ['Amber stone', 'Loading', 'Backend offline', 'No materials'].filter((text) => currentFrame.includes(text)),
                [...expectedTexts],
            );
        }),
    );

    it.live.each([{ framed: true }, { framed: false }])(
        'writes its title and position with framed $framed, its title brighter with focus',
        Effect.fnUntraced(function* ({ framed }) {
            const titled = Effect.fnUntraced(function* (focused: boolean) {
                const { rows, setup } = yield* TestApp.rendered(TuiList, { items: RESULTS, title: 'Materials', framed, focused }, { width: 40, height: 8 });
                const currentRows = yield* rows;
                return { title: currentRows.findIndex((row) => row.includes('Materials')), position: currentRows.some((row) => row.includes('1/3')), color: setup.captureSpans().lines.flatMap(({ spans }) => spans.filter(({ text }) => text.includes('Materials')).map(({ fg }) => fg.toInts())) };
            });
            const lit = yield* titled(true);
            const dim = yield* titled(false);
            assert.deepStrictEqual([lit.title, lit.position, lit.color.length, dim.color.length], [0, true, 1, 1]);
            assert.notDeepEqual(lit.color, dim.color);
        }),
    );
});
