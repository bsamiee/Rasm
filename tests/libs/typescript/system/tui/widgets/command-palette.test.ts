import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { TuiKeymap } from '@rasm/tui/keymap';
import { mountTui } from '@rasm/tui/testing/mount-tui';
import { playTui } from '@rasm/tui/testing/play-tui';
import { TuiCommandPalette } from '@rasm/tui/widgets/command-palette';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 100, height: 24, theme: { depth: 24 } } as const;

const PaletteEvent = UiSchema.TaggedEnum({ Invoked: { id: Schema.String } });
const PaletteMessage = Schema.Union([PaletteEvent, TuiCommandPalette.Event]);

const PaletteCase = OpenTui.component({ name: 'PaletteCase', props: Schema.Struct({ populated: Schema.Boolean }), model: Schema.Null, message: PaletteMessage, events: PaletteMessage }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    subscriptions: ({ props }) => [
        props.populated &&
            TuiKeymap.subscribe([
                { id: 'archive', title: 'Archive', group: 'Project', enabled: false, message: PaletteEvent.Invoked({ id: 'archive' }) },
                { id: 'publish', title: 'Publish', group: 'Project', message: PaletteEvent.Invoked({ id: 'publish' }) },
                { id: 'reload', title: 'Reload', on: { key: 'ctrl+r' }, message: PaletteEvent.Invoked({ id: 'reload' }) },
            ]),
    ],
    view: (h) => h.box.children(TuiCommandPalette(h, { props: { trigger: 'ctrl+p', title: 'Commands', placeholder: 'Find command', empty: 'No command' }, onEmit: (event) => event })),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('CommandPalette', () => {
    it.live(
        'shows each command under its group beside its key',
        Effect.fnUntraced(function* () {
            const { press, setup } = yield* mountTui(PaletteCase, { populated: true }, STAGE);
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
            const { root, overlay, press } = yield* playTui(OpenTuiPlay.make(PaletteCase, { populated: true }), STAGE);
            yield* press('ctrl+p');
            yield* overlay.type('Publish');
            yield* press('return');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [PaletteEvent.Invoked({ id: 'publish' }), TuiCommandPalette.Event.Executed({ id: 'publish' })]);
        }),
    );

    it.effect(
        'puts the command run last first',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* playTui(OpenTuiPlay.make(PaletteCase, { populated: true }), STAGE);
            yield* press('ctrl+r');
            yield* press('ctrl+p');
            yield* overlay.expect(Locator.tag('input')).toExist();
            yield* press('return');
            const reload = PaletteEvent.Invoked({ id: 'reload' });
            assert.deepStrictEqual(root.root.emitted, [reload, reload, TuiCommandPalette.Event.Executed({ id: 'reload' })]);
        }),
    );

    it.effect(
        'stays open on a disabled command until Escape dismisses it',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* playTui(OpenTuiPlay.make(PaletteCase, { populated: true }), STAGE);
            yield* press('ctrl+p');
            yield* overlay.type('Archive');
            yield* press('return');
            yield* overlay.expect(Locator.tag('input')).toHaveValue('Archive');
            assert.deepStrictEqual(root.root.emitted, []);
            yield* press('escape');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [TuiCommandPalette.Event.Dismissed()]);
        }),
    );

    it.effect(
        'says there is no command and closes on Escape',
        Effect.fnUntraced(function* () {
            const { root, overlay, press } = yield* playTui(OpenTuiPlay.make(PaletteCase, { populated: false }), STAGE);
            yield* press('ctrl+p');
            yield* overlay.expect(Locator.text('No command')).toExist();
            yield* press('escape');
            yield* overlay.expect(Locator.tag('input')).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [TuiCommandPalette.Event.Dismissed()]);
        }),
    );
});
