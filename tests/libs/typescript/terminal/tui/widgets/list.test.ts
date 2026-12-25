import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { mountTui } from '@rasm/tui/testing/mount-tui';
import { playTui } from '@rasm/tui/testing/play-tui';
import { List } from '@rasm/tui/widgets/list';
import { Array, Cause, Effect, Function, Match, Option, Schema } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command } from 'effect/ui';
import { Locator, Story } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 100, height: 24, theme: { depth: 24 } } as const;
const RESULTS = [
    { id: 'a', label: 'Amber stone' },
    { id: 'b', label: 'Bronze clay', disabled: true },
    { id: 'c', label: 'Cobalt glass' },
] as const;

const StoryMessages = Schema.TaggedUnion({
    Moved: { by: Schema.Int.check(Schema.isBetween({ minimum: -5, maximum: 5 })) },
    Paged: { by: Schema.Int.check(Schema.isBetween({ minimum: -2, maximum: 2 })) },
    Last: {},
    Pressed: { index: Schema.Int.check(Schema.isBetween({ minimum: -2, maximum: 10 })) },
    Activated: {},
    Toggled: {},
    Queried: { query: Schema.Literals(['', 'amber', 'cobalt', 'zz']) },
    Resized: { height: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 6 })) },
    Scrolled: { offset: Schema.Int.check(Schema.isBetween({ minimum: -2, maximum: 10 })) },
});

const Choosing = Schema.Struct({ filtered: Schema.Boolean });

const ChooseProject = Command.make('test/tui/ChooseProject', { args: Choosing }, ({ filtered }) => List.open({ title: 'Materials', items: AsyncResult.success(RESULTS), empty: 'No materials', ...(filtered && { filter: { placeholder: 'Find material' } }) }));

const Chooser = OpenTui.component({ name: 'Chooser', props: Choosing, model: Schema.Null, message: Schema.Option(List.Item), events: Schema.Option(List.Item) }).make({ init: ($) => $.set(null).run(ChooseProject.make($.props)), update: ($, answer) => $.emit(answer), view: (h) => h.text('Materials') });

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
            const { frame, press, resize } = yield* mountTui(List, { items: AsyncResult.success(items) }, { width: 40, height: 5, theme: { depth: 24 } });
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
            const { root, press } = yield* playTui(OpenTuiPlay.make(List, { items: AsyncResult.success(RESULTS), filter: { placeholder: 'Filter materials' }, empty: 'No materials' }), STAGE);
            root.root.send({ _tag: 'Resized', height: 3 });
            yield* root.expect(Locator.text('Amber stone')).toExist();
            yield* root.type('glass cobalt');
            yield* root.expect(Locator.text('Cobalt glass')).toExist();
            yield* root.expect(Locator.text('Amber stone')).toBeAbsent();
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [List.Event.Activated({ item: RESULTS[2], index: 0 })]);
            yield* root.type('zz');
            yield* root.expect(Locator.text('No materials')).toExist();
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [List.Event.Activated({ item: RESULTS[2], index: 0 })]);
        }),
    );

    it.effect(
        'marks rows apart from the cursor and never activates a disabled one',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* playTui(OpenTuiPlay.make(List, { items: AsyncResult.success(RESULTS), multiple: true }), STAGE);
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
                List.Event.Selected({ ids: ['a'] }),
                List.Event.Highlighted({ item: RESULTS[1], index: 1 }),
                List.Event.Highlighted({ item: RESULTS[2], index: 2 }),
                List.Event.Selected({ ids: ['a', 'c'] }),
                List.Event.Highlighted({ item: RESULTS[0], index: 0 }),
                List.Event.Selected({ ids: ['c'] }),
            ]);
        }),
    );

    it.effect(
        'moves its cursor by page, by vim keys, and by click',
        Effect.fnUntraced(function* () {
            const items = Array.makeBy(8, (index) => ({ id: `item-${index}`, label: `Item ${index}` }));
            const { root, press } = yield* playTui(OpenTuiPlay.make(List, { items: AsyncResult.success(items) }), STAGE);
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
            const { press } = yield* playTui(OpenTuiPlay.make(List, { items: AsyncResult.success(RESULTS), focused: false }), STAGE);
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
            const { root, press } = yield* playTui(OpenTuiPlay.make(List, { items: AsyncResult.success(detailed), filter: { placeholder: 'Search' } }), STAGE);
            root.root.send({ _tag: 'Resized', height: 4 });
            yield* root.expect(Locator.text('Settings')).toExist();
            yield* root.type('cobalt theme -draft');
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
            const { root } = yield* playTui(OpenTuiPlay.make(List, { items: AsyncResult.success(rows), columns, filter: { placeholder: 'Filter table' } }), STAGE);
            root.root.send({ _tag: 'Resized', height: 4 });
            yield* root.expect(Locator.text('Cobalt fallback')).toExist();
            yield* root.type('cobalt ready');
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
            const { root } = yield* playTui(OpenTuiPlay.make(List, { items: AsyncResult.fail('Backend offline') }), STAGE);
            yield* root.expect(Locator.text('Backend offline', { exact: false })).toExist();
        }),
    );

    it.effect(
        'writes its title and position into its frame',
        Effect.fnUntraced(function* () {
            const { root } = yield* playTui(OpenTuiPlay.make(List, { items: AsyncResult.success(RESULTS), title: 'Materials' }), STAGE);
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
            const { root } = yield* playTui(OpenTuiPlay.make(List, { items: AsyncResult.success(RESULTS), title: 'Materials', framed: false }), STAGE);
            yield* root.expect(Locator.text('Materials')).toExist();
            yield* root.expect(Locator.text('1/3')).toExist();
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
                    assert.isAtLeast(model.highlighted, 0);
                    assert.isAtMost(model.highlighted, Math.max(0, visible - 1));
                    assert.isAtLeast(model.offset, 0);
                    assert.isAtMost(model.offset, Math.max(0, visible - model.height));
                    assert.strictEqual(new Set(model.selected).size, model.selected.length);
                    assert.isTrue(emitted.every((event) => event._tag !== 'Activated' || event.item.disabled !== true));
                },
                transition: ({ before, message, after: { highlighted, query, offset, height } }) =>
                    Match.value(message).pipe(
                        Match.tag('Scrolled', Function.constTrue),
                        Match.tag('Activated', 'Toggled', () => highlighted === before.highlighted && offset === before.offset),
                        Match.orElse(() => Math.min(visibleCount(query), height) <= 0 || (highlighted >= offset && highlighted < offset + height)),
                    ),
            },
        ),
    );

    it.effect.each([
        { name: 'the row its filter leaves', filtered: true, typed: 'cobalt', keys: ['return'], answer: Option.some(RESULTS[2]) },
        { name: 'the row the arrow keys reach', filtered: false, typed: '', keys: ['down', 'down', 'return'], answer: Option.some(RESULTS[2]) },
        { name: 'nothing on Escape', filtered: true, typed: 'cobalt', keys: ['escape'], answer: Option.none() },
    ])(
        'answers an overlay with $name',
        Effect.fnUntraced(function* ({ filtered, typed, keys, answer }) {
            const { root, overlay, press } = yield* playTui(OpenTuiPlay.make(Chooser, { filtered }), STAGE);
            yield* overlay.expect(Locator.tag('input')).toHaveCount(filtered ? 1 : 0);
            yield* Effect.when(overlay.type(typed), Effect.succeed(filtered));
            yield* Effect.forEach(keys, press, { discard: true });
            assert.deepStrictEqual(root.root.emitted, [answer]);
        }),
    );
});
