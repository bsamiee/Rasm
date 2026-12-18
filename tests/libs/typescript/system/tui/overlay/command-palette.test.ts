import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { TuiHarness } from '@rasm/tui/harness';
import { KeyMap } from '@rasm/tui/keymap';
import { CommandPalette } from '@rasm/tui/overlay/command-palette';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STAGE = { width: 100, height: 24, depth: 24 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const PaletteEvent = UiSchema.TaggedEnum({ Invoked: { id: Schema.String } });
const PaletteMessage = Schema.Union([PaletteEvent, CommandPalette.Event]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const PaletteCase = OpenTui.component({ name: 'PaletteCase', props: Schema.Struct({ populated: Schema.Boolean }), model: Schema.Null, message: PaletteMessage, events: PaletteMessage }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    subscriptions: ({ props }) => [
        props.populated &&
            KeyMap.subscribe([
                { id: 'archive', desc: 'Archive', category: 'Project', enabled: false, message: PaletteEvent.Invoked({ id: 'archive' }) },
                { id: 'publish', desc: 'Publish', category: 'Project', message: PaletteEvent.Invoked({ id: 'publish' }) },
                { id: 'reload', desc: 'Reload', on: { chord: 'ctrl+r' }, message: PaletteEvent.Invoked({ id: 'reload' }) },
            ]),
    ],
    view: (h) => h.box.children(CommandPalette(h, { props: { trigger: 'ctrl+p', title: 'Commands', placeholder: 'Find command' }, onEmit: (event) => event })),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('CommandPalette', () => {
    it.live(
        'shows each command under its category beside its key',
        Effect.fnUntraced(function* () {
            const { press, setup } = yield* TuiHarness.mount(PaletteCase, { populated: true }, STAGE);
            yield* press('ctrl+p');
            const frame = yield* Effect.promise(() => setup.waitForFrame((drawn) => drawn.includes('Reload')));
            assert.include(frame, 'Project: Archive');
            assert.include(frame, 'Project: Publish');
            assert.match(frame, /Reload +ctrl\+r/v);
        }),
    );

    it.effect(
        'runs the command chosen by its name and reports it',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(PaletteCase, { populated: true }, STAGE);
            yield* press('ctrl+p');
            yield* overlay.type('Publish');
            yield* press('return');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [PaletteEvent.Invoked({ id: 'publish' }), CommandPalette.Event.Executed({ id: 'publish' })]);
        }),
    );

    it.effect(
        'stays open on a disabled command until Escape dismisses it',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(PaletteCase, { populated: true }, STAGE);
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

    it.effect(
        'is dismissed at once when there is no command',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* TuiHarness.play(PaletteCase, { populated: false }, STAGE);
            yield* press('ctrl+p');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [CommandPalette.Event.Dismissed()]);
        }),
    );
});
