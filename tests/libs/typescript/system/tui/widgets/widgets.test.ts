import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertTrue } from '@effect/vitest/utils';
import { TuiHarness } from '@rasm/tui/harness';
import { KeyMap } from '@rasm/tui/keymap';
import { AppShell } from '@rasm/tui/widgets/app-shell';
import { Form } from '@rasm/tui/widgets/form';
import { KeyHints } from '@rasm/tui/widgets/key-hints';
import { List } from '@rasm/tui/widgets/list';
import { Progress } from '@rasm/tui/widgets/progress';
import { Array, Deferred, Duration, Effect, Formatter, Option, Predicate, Redacted, Schema, Stream } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { TestClock } from 'effect/testing';
import { UiSchema } from 'effect/ui';
import { Locator } from 'effect/ui/testing';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const stage = { width: 100, height: 24, depth: 24 } as const;
const panes = { sidebar: 'Explorer', main: 'Editor', inspector: 'Properties' } as const;
const shell = { title: 'Studio', focus: 'inspector', titles: panes } as const;
const results = [
    { id: 'a', label: 'Amber stone' },
    { id: 'b', label: 'Bronze clay', disabled: true },
    { id: 'c', label: 'Cobalt glass' },
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const HintEvent = UiSchema.TaggedEnum({ Saved: {}, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const field = (placeholder: string) =>
    Locator.make(`input ${placeholder}`, (root) =>
        Locator.tag('input')
            .all(root)
            .filter((node) => node.props?.['placeholder'] === placeholder),
    );
const visiblePane = (title: string) =>
    Locator.make(`visible pane ${title}`, (root) =>
        Locator.tag('box')
            .all(root)
            .filter((node) => node.props?.['title'] === title && node.props['visible'] === true),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const EditorForm = Form.make({
    quantity: { label: 'Quantity', placeholder: 'Units', required: 'Quantity is required', schema: Schema.FiniteFromString },
    token: { label: 'Token', placeholder: 'Access token', required: 'Token is required', secret: true },
    note: { label: 'Note', placeholder: 'Optional note' },
});

const ShellCase = OpenTui.component({ name: 'ShellCase', props: AppShell.props, model: Schema.Null, message: AppShell.events, events: AppShell.events }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    view: (h) => h.box.children(AppShell(h, { props: h.props, slots: { sidebar: h.text('Files'), main: h.text('Document'), inspector: h.text('Metadata'), header: h.text('Header'), status: h.text('Ready') }, onEmit: (event) => event })),
});

const HintCase = OpenTui.component({ name: 'HintCase', model: Schema.Null, message: HintEvent, events: HintEvent }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    subscriptions: () => [
        KeyMap.subscribe([
            { on: { chord: 'ctrl+k ctrl+s' }, desc: 'Save project', message: HintEvent.Saved() },
            { on: { chord: 'ctrl+x' }, desc: 'Cancel project', message: HintEvent.Cancelled() },
        ]),
    ],
    view: (h) => h.box.children(KeyHints(h, { props: {} })),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/tui AppShell', () => {
    it.effect(
        'shows all three panes in a wide terminal and only the focused pane when narrow',
        Effect.fnUntraced(function* () {
            const { root, events } = yield* TuiHarness.play(ShellCase, shell, stage);
            yield* root.expect(visiblePane(panes.sidebar)).toExist();
            yield* root.expect(visiblePane(panes.main)).toExist();
            yield* root.expect(visiblePane(panes.inspector)).toExist();
            events.resize(50, 24);
            yield* root.expect(visiblePane(panes.sidebar)).toBeAbsent();
            yield* root.expect(visiblePane(panes.main)).toBeAbsent();
            yield* root.expect(visiblePane(panes.inspector)).toExist();
            events.resize(100, 24);
            yield* root.expect(visiblePane(panes.sidebar)).toExist();
            yield* root.expect(visiblePane(panes.main)).toExist();
        }),
    );

    it.effect(
        'restores focus to main when the active side pane becomes hidden and skips hidden panes when cycling',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(ShellCase, shell, stage);
            root.root.setProps({ ...shell, hidden: ['inspector'] });
            yield* root.expect(visiblePane(panes.inspector)).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [{ _tag: 'Focused', pane: 'main' }]);
            root.root.setProps({ ...shell, focus: 'main', hidden: ['inspector'] });
            yield* press('tab');
            assert.deepStrictEqual(root.root.emitted, [
                { _tag: 'Focused', pane: 'main' },
                { _tag: 'Focused', pane: 'sidebar' },
            ]);
        }),
    );
});

describe('Form and ActionRow', () => {
    it.effect(
        'rejects missing required input, focuses the invalid field, and emits decoded and redacted values when submitted',
        Effect.fnUntraced(function* () {
            const { root, press, type } = yield* TuiHarness.play(EditorForm, { submit: 'Apply settings' }, stage);
            yield* root.expect(field('Units')).toBeFocused();
            yield* root.click('Apply settings');
            yield* root.expect(Locator.text('Quantity is required')).toExist();
            yield* root.expect(field('Units')).toBeFocused();
            assert.deepStrictEqual(root.root.emitted, []);
            yield* type('17');
            yield* press('tab');
            yield* root.expect(field('Access token')).toBeFocused();
            yield* type('private-key');
            yield* root.click('Apply settings');
            const [submitted] = root.root.emitted;
            assert.strictEqual(root.root.emitted.length, 1);
            assertDefined(submitted);
            assertTrue(Predicate.isTagged(submitted, 'Submitted'));
            assert.strictEqual(submitted.values.quantity, 17);
            assert.strictEqual(Redacted.value(submitted.values.token), 'private-key');
            assert.deepStrictEqual(submitted.values.note, Option.none());
            assert.strictEqual(Formatter.formatJson(submitted.values.token), '"<redacted>"');
        }),
    );

    it.effect(
        'does not emit when the required field cannot be decoded, even with every required field filled',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(EditorForm, { submit: 'Apply settings', initial: { quantity: 'not a number', token: 'supplied' } }, stage);
            yield* root.click('Apply settings');
            assert.deepStrictEqual(root.root.emitted, []);
            yield* root.expect(field('Units')).toBeFocused();
        }),
    );

    it.effect(
        'cancels without emitting form values',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(EditorForm, { submit: 'Apply settings', initial: { quantity: '8', token: 'supplied' } }, stage);
            yield* press('escape');
            assert.deepStrictEqual(root.root.emitted, [{ _tag: 'Cancelled' }]);
        }),
    );
});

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
        'places the cursor in the measured headless viewport at the bottom and emits the corresponding row',
        Effect.fnUntraced(function* () {
            const items = Array.makeBy(12, (index) => ({ id: `row-${index}`, label: `Row ${index.toString().padStart(2, '0')}` }));
            const { root, press } = yield* TuiHarness.play(List, { items: AsyncResult.success(items) }, stage);
            root.root.send({ _tag: 'Resized', height: 3 });
            yield* root.expect(Locator.text('Row 00')).toExist();
            yield* root.expect(Locator.text('Row 02')).toExist();
            yield* root.expect(Locator.text('Row 03')).toBeAbsent();
            yield* press('end');
            yield* root.expect(Locator.text('Row 00')).toBeAbsent();
            yield* root.expect(Locator.text('Row 09')).toExist();
            yield* root.expect(Locator.text('Row 11')).toExist();
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [List.Event.Highlighted({ item: { id: 'row-11', label: 'Row 11' }, index: 11 }), List.Event.Activated({ item: { id: 'row-11', label: 'Row 11' }, index: 11 })]);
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

describe('@rasm/tui Progress', () => {
    it.live(
        'reports working, done and clear program statuses to a native terminal session',
        Effect.fnUntraced(function* () {
            const working = yield* Deferred.make<typeof Progress.Sample.Type>();
            const finishing = yield* Deferred.make<typeof Progress.Sample.Type>();
            const samples = Stream.concat(working.pipe(Deferred.await, Stream.fromEffect), finishing.pipe(Deferred.await, Stream.fromEffect));
            const records = yield* Effect.scoped(
                Effect.gen(function* () {
                    const { setup } = yield* TuiHarness.mount(Progress, { samples, label: 'Building', record: { id: 'build', app: 'Studio' } }, { width: 40, height: 3 });
                    const status = vi.spyOn(setup.renderer, 'setProgramStatus');
                    yield* Deferred.succeed(working, Progress.Sample.cases.Determinate.make({ value: 2, max: 8 }));
                    yield* Effect.yieldNow;
                    const running = yield* Effect.promise(() => setup.waitForFrame((frame) => frame.includes('25%')));
                    assert.include(running, '25%');
                    assert.include(running, '█');
                    assert.deepInclude(
                        status.mock.calls.map(([record]) => record),
                        { id: 'build', app: 'Studio', title: 'Building', message: '25%', state: 'working', progress: 25 },
                    );
                    yield* Deferred.succeed(finishing, Progress.Sample.cases.Determinate.make({ value: 8, max: 8 }));
                    yield* Effect.yieldNow;
                    assert.include(yield* Effect.promise(() => setup.waitForFrame((frame) => frame.includes('100%'))), '100%');
                    assert.deepInclude(
                        status.mock.calls.map(([record]) => record),
                        { id: 'build', app: 'Studio', title: 'Building', message: '100%', state: 'done' },
                    );
                    return status;
                }),
            );
            assert.deepInclude(
                records.mock.calls.map(([record]) => record),
                { id: 'build', state: 'clear' },
            );
            records.mockRestore();
        }),
    );

    it.effect.each([
        { value: 0, bar: '░░░░░░░░', text: '0%' },
        { value: 19, bar: '██▍░░░░░', text: '29.69%' },
        { value: 90, bar: '████████', text: '100%' },
    ])(
        'draws an eight-cell bar for $value/64 with eighth-cell precision',
        Effect.fnUntraced(function* ({ value, bar, text }) {
            const samples = Stream.concat(Stream.succeed(Progress.Sample.cases.Determinate.make({ value, max: 64 })), Stream.never);
            const { root } = yield* TuiHarness.play(Progress, { samples }, { width: 30, height: 3 });
            root.root.send({ _tag: 'Measured', metrics: { cells: 8, frame: Option.none(), reserve: 4 } });
            yield* root.expect(Locator.text(text, { exact: true })).toExist();
            yield* root.expect(Locator.text(bar, { exact: true })).toExist();
        }),
    );

    it.effect(
        'moves an indeterminate pulse at the frame interval without claiming a numeric percentage',
        Effect.fnUntraced(function* () {
            const samples = Stream.concat(Stream.succeed(Progress.Sample.cases.Indeterminate.make({ valueText: 'Scanning' })), Stream.never);
            const { root } = yield* TuiHarness.play(Progress, { samples }, { width: 30, height: 3 });
            root.root.send({ _tag: 'Measured', metrics: { cells: 8, frame: Option.some(Duration.millis(100)), reserve: 4 } });
            yield* root.expect(Locator.text('Scanning')).toExist();
            const before = root.root.all(Locator.tag('span')).map(Locator.textOf).join('');
            assert.strictEqual(before, '░████░░░');
            yield* TestClock.adjust(Duration.millis(100));
            yield* root.expect(Locator.text('Scanning')).toExist();
            const after = root.root.all(Locator.tag('span')).map(Locator.textOf).join('');
            assert.strictEqual(after, '░░████░░');
            assert.notMatch(root.root.text(), /\d+%/u);
        }),
    );
});

describe('@rasm/tui KeyHints', () => {
    it.effect(
        'displays active key hints and removes the pending prefix when a chord executes',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(HintCase, {}, stage);
            yield* root.expect(Locator.text('Cancel project')).toExist();
            yield* press('ctrl+k');
            yield* root.expect(Locator.text('Save project')).toExist();
            const before = root.root.all(Locator.tag('text')).map(Locator.textOf);
            assert.strictEqual(before.length, 2);
            const [prefix] = before;
            assertDefined(prefix);
            assert.match(prefix, /k$/iu);
            assert.deepStrictEqual(root.root.emitted, []);
            yield* press('ctrl+s');
            yield* root.expect(Locator.text('Cancel project')).toExist();
            yield* root.expect(Locator.text(prefix, { exact: true })).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [HintEvent.Saved()]);
        }),
    );
});
