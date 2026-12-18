import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { TuiHarness } from '@rasm/tui/harness';
import { KeyMap } from '@rasm/tui/keymap';
import { Theme } from '@rasm/tui/theme';
import { AppShell } from '@rasm/tui/widgets/app-shell';
import { Cause, Effect, Schema } from 'effect';
import { Route, RouterStack, UiSchema } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STAGE = { width: 100, height: 24, depth: 24 } as const;
const PANES = { sidebar: 'Explorer', main: 'Editor', inspector: 'Properties' } as const;
const SHELL = { title: 'Studio', focus: 'inspector', titles: PANES } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Routes = Route.union({ Home: Route.make('/'), Detail: Route.make('/detail') });
const ShellCommand = UiSchema.TaggedEnum({ Pinged: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const visiblePane = (title: string) =>
    Locator.make(`visible pane ${title}`, (root) =>
        Locator.tag('box')
            .all(root)
            .filter((node) => node.props?.['title'] === title && node.props['visible'] === true),
    );

const visibleBox = (label: string) =>
    Locator.make(`visible screen ${label}`, (root) =>
        Locator.tag('box')
            .all(root)
            .filter((node) => node.props?.['visible'] === true && Locator.textOf(node).includes(label)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const ShellCase = OpenTui.component({ name: 'ShellCase', props: AppShell.props, model: Schema.Null, message: Schema.Union([AppShell.events, ShellCommand]), events: AppShell.events }).make({
    init: () => null,
    update: ($, message) => (message._tag === 'Pinged' ? $.model : $.emit(message)),
    subscriptions: () => [KeyMap.subscribe([{ id: 'ping', desc: 'Ping workspace', message: ShellCommand.Pinged() }])],
    view: (h) => h.box.children(AppShell(h, { props: h.props, slots: { sidebar: h.text('Files'), main: h.text('Document'), inspector: h.text('Metadata'), header: h.text('Header'), status: h.text('Ready') }, onEmit: (event) => event })),
});

const ScreenStackCase = OpenTui.component({ name: 'ScreenStackCase', props: Schema.Struct({ stack: RouterStack.Stack(Routes) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.box.children(AppShell.screens(h, { entries: h.props.stack, screen: (s, entry) => s.el('text').children(entry.route._tag) })),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('AppShell', () => {
    it.effect(
        'shows every pane from the measure up and the focused one alone below it',
        Effect.fnUntraced(function* () {
            const { root, events } = yield* TuiHarness.play(ShellCase, SHELL, { ...STAGE, width: Theme.measure });
            yield* root.expect(visiblePane(PANES.sidebar)).toExist();
            yield* root.expect(visiblePane(PANES.main)).toExist();
            yield* root.expect(visiblePane(PANES.inspector)).toExist();
            events.resize(Theme.measure - 1, 24);
            yield* root.expect(visiblePane(PANES.sidebar)).toBeAbsent();
            yield* root.expect(visiblePane(PANES.main)).toBeAbsent();
            yield* root.expect(visiblePane(PANES.inspector)).toExist();
            events.resize(Theme.measure, 24);
            yield* root.expect(visiblePane(PANES.sidebar)).toExist();
            yield* root.expect(visiblePane(PANES.main)).toExist();
        }),
    );

    it.effect(
        'returns focus to the main pane when the focused one is hidden',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(ShellCase, SHELL, STAGE);
            root.root.setProps({ ...SHELL, hidden: ['inspector'] });
            yield* root.expect(visiblePane(PANES.inspector)).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [{ _tag: 'Focused', pane: 'main' }]);
        }),
    );

    it.effect(
        'passes over a hidden pane on Tab',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(ShellCase, { ...SHELL, focus: 'main', hidden: ['inspector'] }, STAGE);
            yield* press('tab');
            assert.deepStrictEqual(root.root.emitted, [{ _tag: 'Focused', pane: 'sidebar' }]);
        }),
    );

    it.effect(
        'leaves Tab unbound when one pane remains',
        Effect.fnUntraced(function* () {
            const { press } = yield* TuiHarness.play(ShellCase, { ...SHELL, focus: 'main', hidden: ['sidebar', 'inspector'] }, STAGE);
            assert.match(Cause.pretty(yield* press('tab').pipe(Effect.sandbox, Effect.flip)), /nothing listens for "tab"/v);
        }),
    );

    it.effect(
        'reports the toggle of each side pane on its chord',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(ShellCase, { ...SHELL, toggles: { sidebar: 'ctrl+b', inspector: 'ctrl+i' } }, STAGE);
            yield* press('ctrl+b');
            yield* press('ctrl+i');
            assert.deepStrictEqual(root.root.emitted, [
                { _tag: 'Toggled', pane: 'sidebar' },
                { _tag: 'Toggled', pane: 'inspector' },
            ]);
        }),
    );

    it.effect(
        'reports a command run from the palette and nothing on its dismissal',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(ShellCase, { ...SHELL, palette: { trigger: 'ctrl+p', title: 'Commands' } }, STAGE);
            yield* press('ctrl+p');
            yield* overlay.expect(Locator.tag('input')).toExist();
            yield* press('escape');
            assert.deepStrictEqual(root.root.emitted, []);
            yield* press('ctrl+p');
            yield* overlay.type('Ping');
            yield* press('return');
            assert.deepStrictEqual(root.root.emitted, [{ _tag: 'Executed', id: 'ping' }]);
        }),
    );

    it.effect(
        'keeps covered screens mounted out of sight',
        Effect.fnUntraced(function* () {
            const stack = [
                { id: 1, route: Routes.Home() },
                { id: 2, route: Routes.Detail() },
            ] as const;
            const { root } = yield* TuiHarness.play(ScreenStackCase, { stack }, STAGE);
            yield* root.expect(visibleBox('Detail')).toExist();
            yield* root.expect(visibleBox('Home')).toBeAbsent();
            yield* root.expect(Locator.text('Home')).toExist();
        }),
    );
});
