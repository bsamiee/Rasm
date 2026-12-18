import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { TuiHarness } from '@rasm/tui/harness';
import { KeyMap } from '@rasm/tui/keymap';
import { CommandPalette } from '@rasm/tui/overlay/command-palette';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const stage = { width: 100, height: 24, depth: 24 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const PaletteEvent = UiSchema.TaggedEnum({ Invoked: { id: Schema.String } });
const PaletteMessage = Schema.Union([PaletteEvent, CommandPalette.Event]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const PaletteCase = OpenTui.component({ name: 'PaletteCase', model: Schema.Null, message: PaletteMessage, events: PaletteMessage }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    subscriptions: () => [
        KeyMap.subscribe([
            { id: 'archive', desc: 'Archive', category: 'Project', enabled: false, message: PaletteEvent.Invoked({ id: 'archive' }) },
            { id: 'publish', desc: 'Publish', category: 'Project', message: PaletteEvent.Invoked({ id: 'publish' }) },
        ]),
    ],
    view: (h) => h.box.children(CommandPalette(h, { props: { trigger: 'ctrl+p', title: 'Commands', placeholder: 'Find command' }, onEmit: (event) => event })),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/tui CommandPalette', () => {
    it.effect(
        'executes an enabled command by its searched title and reports the chosen identity',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(PaletteCase, {}, stage);
            yield* press('ctrl+p');
            yield* overlay.expect(Locator.tag('input')).toExist();
            yield* overlay.type('Publish');
            yield* press('return');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [PaletteEvent.Invoked({ id: 'publish' }), CommandPalette.Event.Executed({ id: 'publish' })]);
        }),
    );

    it.effect(
        'keeps disabled results from running and reports dismissal',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(PaletteCase, {}, stage);
            yield* press('ctrl+p');
            yield* overlay.type('Archive');
            yield* press('return');
            yield* overlay.expect(Locator.tag('input')).toHaveValue('Archive');
            assert.deepStrictEqual(root.root.emitted, []);
            yield* press('escape');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [CommandPalette.Event.Dismissed()]);
        }),
    );
});
