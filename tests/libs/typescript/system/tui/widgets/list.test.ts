import { assert, describe, it } from '@effect/vitest';
import { TuiHarness } from '@rasm/tui/harness';
import { List } from '@rasm/tui/widgets/list';
import { Array, Cause, Effect, Equal, Function, Match, Schema } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Locator, Story } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 100, height: 24, depth: 24 } as const;
const RESULTS = [
    { id: 'a', label: 'Amber stone' },
    { id: 'b', label: 'Bronze clay', disabled: true },
    { id: 'c', label: 'Cobalt glass' },
] as const;

const StoryMessages = Schema.TaggedUnion({
    Moved: { by: Schema.Int.check(Schema.isBetween({ minimum: -5, maximum: 5 })) },
    Paged: { by: Schema.Int.check(Schema.isBetween({ minimum: -2, maximum: 2 })) },
    First: {},
    Last: {},
    Picked: { index: Schema.Int.check(Schema.isBetween({ minimum: -2, maximum: 10 })) },
    Activated: {},
    Toggled: {},
    Queried: { query: Schema.Literals(['', 'amber', 'cobalt', 'zz']) },
    Resized: { height: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 6 })) },
    Scrolled: { start: Schema.Int.check(Schema.isBetween({ minimum: -2, maximum: 10 })) },
});

const visibleCount = (query: string) =>
    Match.value(query).pipe(
        Match.when('', () => RESULTS.length),
        Match.when('zz', () => 0),
        Match.orElse(() => 1),
    );

// --- [TESTS] ---------------------------------------------------------------------------

describe('List', () => {
    it.live(
        'draws the rows its terminal has room for, through a resize and a jump to the end',
        Effect.fnUntraced(function* () {
            const items = Array.makeBy(12, (index) => ({ id: `row-${index}`, label: `Row ${index.toString().padStart(2, '0')}` }));
            const { frame, press, resize } = yield* TuiHarness.mount(List, { items: AsyncResult.success(items) }, { width: 40, height: 5, depth: 24 });
            const initial = yield* frame;
            assert.include(initial, 'Row 00');
            assert.include(initial, 'Row 02');
            assert.notInclude(initial, 'Row 03');
            yield* resize(40, 7);
            const enlarged = yield* frame;
            assert.include(enlarged, 'Row 04');
            assert.notInclude(enlarged, 'Row 05');
            yield* press('end');
            const bottom = yield* frame;
            assert.notInclude(bottom, 'Row 00');
            assert.include(bottom, 'Row 07');
            assert.include(bottom, 'Row 11');
        }),
    );

    it.effect(
        'filters by words in any order and activates nothing once no row matches',
        Effect.fnUntraced(function* () {
            const { root, press, type } = yield* TuiHarness.play(List, { items: AsyncResult.success(RESULTS), filter: { placeholder: 'Filter materials' }, empty: 'No materials' }, STAGE);
            root.root.send({ _tag: 'Resized', height: 3 });
            yield* root.expect(Locator.text('Amber stone')).toExist();
            yield* type('glass cobalt');
            yield* root.expect(Locator.text('Cobalt glass')).toExist();
            yield* root.expect(Locator.text('Amber stone')).toBeAbsent();
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [List.Event.Activated({ item: RESULTS[2], index: 0 })]);
            yield* type('zz');
            yield* root.expect(Locator.text('No materials')).toExist();
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [List.Event.Activated({ item: RESULTS[2], index: 0 })]);
        }),
    );

    it.effect(
        'marks rows apart from the cursor and never activates a disabled one',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(List, { items: AsyncResult.success(RESULTS), multiple: true }, STAGE);
            root.root.send({ _tag: 'Resized', height: 3 });
            yield* root.expect(Locator.text(RESULTS[0].label)).toExist();
            yield* press('space');
            yield* press('down');
            yield* press('return');
            yield* press('down');
            yield* press('space');
            yield* press('home');
            yield* press('space');
            assert.deepStrictEqual(root.root.emitted, [
                List.Event.Marked({ ids: ['a'] }),
                List.Event.Highlighted({ item: RESULTS[1], index: 1 }),
                List.Event.Highlighted({ item: RESULTS[2], index: 2 }),
                List.Event.Marked({ ids: ['a', 'c'] }),
                List.Event.Highlighted({ item: RESULTS[0], index: 0 }),
                List.Event.Marked({ ids: ['c'] }),
            ]);
        }),
    );

    it.effect(
        'moves its cursor by page, by vim keys, and by click',
        Effect.fnUntraced(function* () {
            const items = Array.makeBy(8, (index) => ({ id: `item-${index}`, label: `Item ${index}` }));
            const { root, press } = yield* TuiHarness.play(List, { items: AsyncResult.success(items) }, STAGE);
            root.root.send({ _tag: 'Resized', height: 3 });
            yield* root.expect(Locator.text('Item 0')).toExist();
            yield* press('pagedown');
            yield* press('k');
            yield* press('shift+g');
            yield* press('gg');
            yield* press('j');
            yield* root.click('Item 2');
            assert.deepStrictEqual(root.root.emitted, [
                List.Event.Highlighted({ item: { id: 'item-3', label: 'Item 3' }, index: 3 }),
                List.Event.Highlighted({ item: { id: 'item-2', label: 'Item 2' }, index: 2 }),
                List.Event.Highlighted({ item: { id: 'item-7', label: 'Item 7' }, index: 7 }),
                List.Event.Highlighted({ item: { id: 'item-0', label: 'Item 0' }, index: 0 }),
                List.Event.Highlighted({ item: { id: 'item-1', label: 'Item 1' }, index: 1 }),
                List.Event.Highlighted({ item: { id: 'item-2', label: 'Item 2' }, index: 2 }),
            ]);
        }),
    );

    it.effect(
        'leaves keys unbound without focus',
        Effect.fnUntraced(function* () {
            const { press } = yield* TuiHarness.play(List, { items: AsyncResult.success(RESULTS), focused: false }, STAGE);
            assert.match(Cause.pretty(yield* press('down').pipe(Effect.sandbox, Effect.flip)), /nothing listens for "down"/v);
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
            const { root, press, type } = yield* TuiHarness.play(List, { items: AsyncResult.success(detailed), filter: { placeholder: 'Search' } }, STAGE);
            root.root.send({ _tag: 'Resized', height: 4 });
            yield* root.expect(Locator.text('Settings')).toExist();
            yield* type('cobalt theme -draft');
            yield* root.expect(Locator.text('Cobalt studio')).toExist();
            yield* root.expect(Locator.text('Settings')).toExist();
            yield* root.expect(Locator.text('Cobalt draft')).toBeAbsent();
            const spans = root.root.all(Locator.tag('span')).map(Locator.textOf);
            assert.includeMembers(spans, ['Cobalt', 'theme']);
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [List.Event.Activated({ item: detailed[1], index: 0 })]);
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
            const columns = [{ title: 'Name' }, { title: 'Version' }, { title: 'Status' }] as const;
            const { root, type } = yield* TuiHarness.play(List, { items: AsyncResult.success(rows), columns, filter: { placeholder: 'Filter table' } }, STAGE);
            root.root.send({ _tag: 'Resized', height: 4 });
            yield* root.expect(Locator.text('Cobalt fallback')).toExist();
            yield* type('cobalt ready');
            yield* root.expect(Locator.text('Cobalt')).toExist();
            yield* root.expect(Locator.text('Ready')).toExist();
            yield* root.expect(Locator.text('Amber')).toBeAbsent();
            const spans = root.root.all(Locator.tag('span')).map(Locator.textOf);
            assert.deepStrictEqual(spans, ['Cobalt', 'Ready']);
        }),
    );

    it.effect(
        'shows why its items failed to load',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(List, { items: AsyncResult.fail('Backend offline') }, STAGE);
            yield* root.expect(Locator.text('Backend offline')).toExist();
        }),
    );

    it.effect(
        'writes its title and position into its frame',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(List, { items: AsyncResult.success(RESULTS), title: 'Materials' }, STAGE);
            assert.deepStrictEqual(
                root.root
                    .all(Locator.tag('box'))
                    .slice(0, 1)
                    .map(({ props }) => [props?.['title'], props?.['bottomTitle']]),
                [['Materials', '1/3']],
            );
        }),
    );

    it.effect(
        'writes its title and position as text inside another panel',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(List, { items: AsyncResult.success(RESULTS), title: 'Materials', ground: 'panel' }, STAGE);
            yield* root.expect(Locator.text('Materials', { exact: true })).toExist();
            yield* root.expect(Locator.text('1/3', { exact: true })).toExist();
        }),
    );

    it.effect('keeps its cursor and window in range and its marks unique through any messages', () =>
        Story.check(
            List,
            { items: AsyncResult.success(RESULTS), multiple: true },
            {
                messages: StoryMessages,
                invariant: ({ model, emitted }) => {
                    const visible = visibleCount(model.query);
                    assert.isAtLeast(model.cursor, 0);
                    assert.isAtMost(model.cursor, Math.max(0, visible - 1));
                    assert.isAtLeast(model.viewport.offset, 0);
                    assert.isAtMost(model.viewport.offset, Math.max(0, visible - model.viewport.height));
                    assert.strictEqual(new Set(model.marked).size, model.marked.length);
                    assert.isTrue(emitted.every((event) => event._tag !== 'Activated' || event.item.disabled !== true));
                },
                transition: ({ before, message, after: { cursor, query, viewport } }) =>
                    Match.value(message).pipe(
                        Match.tags({ Activated: () => cursor === before.cursor && Equal.equals(viewport, before.viewport), Toggled: () => cursor === before.cursor && Equal.equals(viewport, before.viewport), Scrolled: Function.constTrue }),
                        Match.orElse(() => Math.min(visibleCount(query), viewport.height) <= 0 || (cursor >= viewport.offset && cursor < viewport.offset + viewport.height)),
                    ),
            },
        ),
    );
});
