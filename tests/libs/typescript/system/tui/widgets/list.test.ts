import { assert, describe, it } from '@effect/vitest';
import { TuiHarness } from '@rasm/tui/harness';
import { List } from '@rasm/tui/widgets/list';
import { Array, Effect } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const stage = { width: 100, height: 24, depth: 24 } as const;
const results = [
    { id: 'a', label: 'Amber stone' },
    { id: 'b', label: 'Bronze clay', disabled: true },
    { id: 'c', label: 'Cobalt glass' },
] as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/tui List', () => {
    it.live(
        'limits native rows to terminal height, grows the window on resize, and scrolls to the last row',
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
        'filters labels by permuted words and reports empty results without activating stale selections',
        Effect.fnUntraced(function* () {
            const { root, press, type } = yield* TuiHarness.play(List, { items: AsyncResult.success(results), filter: { placeholder: 'Filter materials' }, empty: 'No materials' }, stage);
            root.root.send({ _tag: 'Resized', height: 3 });
            yield* root.expect(Locator.text('Amber stone')).toExist();
            yield* type('glass cobalt');
            yield* root.expect(Locator.text('Cobalt glass')).toExist();
            yield* root.expect(Locator.text('Amber stone')).toBeAbsent();
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [List.Event.Activated({ item: results[2], index: 0 })]);
            yield* type('zz');
            yield* root.expect(Locator.text('No materials')).toExist();
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [List.Event.Activated({ item: results[2], index: 0 })]);
        }),
    );

    it.effect(
        'does not activate disabled rows and toggles the marked ids independently of the cursor',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(List, { items: AsyncResult.success(results), multiple: true }, stage);
            root.root.send({ _tag: 'Resized', height: 3 });
            yield* root.expect(Locator.text(results[0].label)).toExist();
            yield* press('space');
            yield* press('down');
            yield* press('return');
            yield* press('down');
            yield* press('space');
            yield* press('home');
            yield* press('space');
            assert.deepStrictEqual(root.root.emitted, [
                List.Event.Marked({ ids: ['a'] }),
                List.Event.Highlighted({ item: results[1], index: 1 }),
                List.Event.Highlighted({ item: results[2], index: 2 }),
                List.Event.Marked({ ids: ['a', 'c'] }),
                List.Event.Highlighted({ item: results[0], index: 0 }),
                List.Event.Marked({ ids: ['c'] }),
            ]);
        }),
    );

    it.effect(
        'ranks label hits above detail hits, supports cross-field and negated queries, and highlights matched spans in label and detail',
        Effect.fnUntraced(function* () {
            const detailed = [
                { id: 'detail', label: 'Settings', detail: 'Cobalt theme' },
                { id: 'label', label: 'Cobalt studio', detail: 'Workspace theme' },
                { id: 'excluded', label: 'Cobalt draft', detail: 'Temporary' },
            ] as const;
            const { root, press, type } = yield* TuiHarness.play(List, { items: AsyncResult.success(detailed), filter: { placeholder: 'Search' } }, stage);
            root.root.send({ _tag: 'Resized', height: 4 });
            yield* type('cobalt theme -draft');
            yield* root.expect(Locator.text('Cobalt studio')).toExist();
            yield* root.expect(Locator.text('Settings')).toExist();
            yield* root.expect(Locator.text('Cobalt draft')).toBeAbsent();
            const spans = root.root.all(Locator.tag('span')).map(Locator.textOf);
            assert.include(spans, 'Cobalt');
            assert.include(spans, 'theme');
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [List.Event.Activated({ item: detailed[1], index: 0 })]);
        }),
    );

    it.effect(
        'filters columnar cells and highlights per-cell matched spans without cross-cell offset drift',
        Effect.fnUntraced(function* () {
            const rows = [
                { id: 'row-a', label: 'Primary', cells: ['Cobalt', 'v4.2', 'Ready'] },
                { id: 'row-b', label: 'Secondary', cells: ['Amber', 'v1.0', 'Paused'] },
            ] as const;
            const columns = [{ title: 'Name' }, { title: 'Version' }, { title: 'Status' }] as const;
            const { root, type } = yield* TuiHarness.play(List, { items: AsyncResult.success(rows), columns, filter: { placeholder: 'Filter table' } }, stage);
            root.root.send({ _tag: 'Resized', height: 4 });
            yield* type('cobalt ready');
            yield* root.expect(Locator.text('Cobalt')).toExist();
            yield* root.expect(Locator.text('Ready')).toExist();
            yield* root.expect(Locator.text('Amber')).toBeAbsent();
            const spans = root.root.all(Locator.tag('span')).map(Locator.textOf);
            assert.deepStrictEqual(spans, ['Cobalt', 'Ready']);
        }),
    );
});
