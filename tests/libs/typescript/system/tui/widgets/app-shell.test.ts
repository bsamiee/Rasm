import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { TuiHarness } from '@rasm/tui/harness';
import { AppShell } from '@rasm/tui/widgets/app-shell';
import { Effect, Schema } from 'effect';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const stage = { width: 100, height: 24, depth: 24 } as const;
const panes = { sidebar: 'Explorer', main: 'Editor', inspector: 'Properties' } as const;
const shell = { title: 'Studio', focus: 'inspector', titles: panes } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const visiblePane = (title: string) =>
    Locator.make(`visible pane ${title}`, (root) =>
        Locator.tag('box')
            .all(root)
            .filter((node) => node.props?.['title'] === title && node.props['visible'] === true),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const ShellCase = OpenTui.component({ name: 'ShellCase', props: AppShell.props, model: Schema.Null, message: AppShell.events, events: AppShell.events }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    view: (h) => h.box.children(AppShell(h, { props: h.props, slots: { sidebar: h.text('Files'), main: h.text('Document'), inspector: h.text('Metadata'), header: h.text('Header'), status: h.text('Ready') }, onEmit: (event) => event })),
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
