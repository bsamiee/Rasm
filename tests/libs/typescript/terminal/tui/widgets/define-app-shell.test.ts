import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { playTui } from '@rasm/tui/testing/play-tui';
import { defineAppShell } from '@rasm/tui/widgets/define-app-shell';
import { Cause, Effect, Record, Schema } from 'effect';
import { Locator } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 100, height: 24, theme: { depth: 24 } } as const;
const PANES = { sidebar: { title: 'Explorer', toggle: 'ctrl+b' }, main: { title: 'Editor', grow: 3 }, inspector: { title: 'Properties', toggle: 'ctrl+i' } } as const;
const SHELL = { title: 'Studio', focus: 'inspector', panes: PANES } as const;

const hide = (...names: readonly (keyof typeof PANES)[]) => Record.map(PANES, (pane, name) => ({ ...pane, hidden: names.includes(name) }));

const Shell = defineAppShell(['sidebar', 'main', 'inspector']);

const visiblePane = (title: string) =>
    Locator.make(`visible pane ${title}`, (root) =>
        Locator.tag('box')
            .all(root)
            .filter((node) => node.props?.['title'] === title && node.props['visible'] === true),
    );

const ShellCase = OpenTui.component({ name: 'ShellCase', props: Shell.props, model: Schema.Null, message: Shell.events, events: Shell.events }).make({
    init: () => null,
    update: ($, message) => $.emit(message),
    view: (h) => h.box.children(Shell(h, { props: h.props, slots: { sidebar: h.text('Files'), main: h.text('Document'), inspector: h.text('Metadata'), header: h.text('Header'), status: h.text('Ready') }, onEmit: (event) => event })),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('AppShell', () => {
    it.effect(
        'shows every pane from its narrow width up and the focused one alone below it',
        Effect.fnUntraced(function* () {
            const { root, events } = yield* playTui(OpenTuiPlay.make(ShellCase, { ...SHELL, narrow: 60 }), { ...STAGE, width: 60 });
            yield* root.expect(visiblePane(PANES.sidebar.title)).toExist();
            yield* root.expect(visiblePane(PANES.main.title)).toExist();
            yield* root.expect(visiblePane(PANES.inspector.title)).toExist();
            events.resize(59, 24);
            yield* root.expect(visiblePane(PANES.sidebar.title)).toBeAbsent();
            yield* root.expect(visiblePane(PANES.main.title)).toBeAbsent();
            yield* root.expect(visiblePane(PANES.inspector.title)).toExist();
            events.resize(60, 24);
            yield* root.expect(visiblePane(PANES.sidebar.title)).toExist();
            yield* root.expect(visiblePane(PANES.main.title)).toExist();
        }),
    );

    it.effect(
        'moves focus to the widest pane when the focused one is hidden',
        Effect.fnUntraced(function* () {
            const { root } = yield* playTui(OpenTuiPlay.make(ShellCase, SHELL), STAGE);
            root.root.setProps({ ...SHELL, panes: hide('inspector') });
            yield* root.expect(visiblePane(PANES.inspector.title)).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [{ _tag: 'Focused', pane: 'main' }]);
        }),
    );

    it.effect(
        'passes over a hidden pane on Tab',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* playTui(OpenTuiPlay.make(ShellCase, { ...SHELL, focus: 'main', panes: hide('inspector') }), STAGE);
            yield* press('tab');
            assert.deepStrictEqual(root.root.emitted, [{ _tag: 'Focused', pane: 'sidebar' }]);
        }),
    );

    it.effect(
        'leaves Tab unbound when one pane remains',
        Effect.fnUntraced(function* () {
            const { press } = yield* playTui(OpenTuiPlay.make(ShellCase, { ...SHELL, focus: 'main', panes: hide('sidebar', 'inspector') }), STAGE);
            assert.match(Cause.pretty(yield* press('tab').pipe(Effect.sandbox, Effect.flip)), /nothing listens for "tab"/v);
        }),
    );

    it.effect(
        'reports the toggle of each side pane on its key',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* playTui(OpenTuiPlay.make(ShellCase, SHELL), STAGE);
            yield* press('ctrl+b');
            yield* press('ctrl+i');
            assert.deepStrictEqual(root.root.emitted, [
                { _tag: 'Toggled', pane: 'sidebar' },
                { _tag: 'Toggled', pane: 'inspector' },
            ]);
        }),
    );
});
