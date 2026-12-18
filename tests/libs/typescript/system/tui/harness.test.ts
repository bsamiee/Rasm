import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { TuiHarness } from '@rasm/tui/harness';
import { KeyMap } from '@rasm/tui/keymap';
import { Cause, Effect, Schema } from 'effect';
import { Case, Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STAGE = { width: 30, height: 4, depth: 24 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Draft = OpenTui.component({ name: 'Draft', props: Schema.Struct({ label: Schema.String }), model: Schema.String, message: Schema.String }).make({
    init: () => '',
    update: (_, text) => text,
    subscriptions: ({ model }) => [KeyMap.subscribe([{ on: 'accept', message: `${model}!` }])],
    view: (h, text) =>
        h.box.style({ flexDirection: 'column' }).children(
            h.input
                .style({ width: 20 })
                .focused(true)
                .value(text)
                .on('input', ({ value }) => value),
            h.box
                .style({ width: 12, height: 1 })
                .on('mousedown', 'clicked')
                .children(h.text(`${h.props.label}:${text}`)),
        ),
});

const DraftCases = Case.make(Draft, { seeded: { props: { label: 'Note' }, messages: ['hello'] } });

// --- [TESTS] ---------------------------------------------------------------------------

describe('TuiHarness', () => {
    it.effect(
        'plays a case whose key bindings answer',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.fromCase(DraftCases.seeded, STAGE);
            yield* root.expect(Locator.text('Note:hello')).toExist();
            yield* press('return');
            yield* root.expect(Locator.text('Note:hello!')).toExist();
        }),
    );

    it.effect.each(['', '<missing>'])(
        'refuses %j, which holds no key stroke',
        Effect.fnUntraced(function* (key) {
            const { press } = yield* TuiHarness.play(Draft, { label: 'Note' }, STAGE);
            assert.isTrue(Cause.isIllegalArgumentError(yield* press(key).pipe(Effect.catchDefect(Effect.succeed))));
        }),
    );

    it.live(
        'types and pastes into the focused input',
        Effect.fnUntraced(function* () {
            const { frame, type, paste } = yield* TuiHarness.mount(Draft, { label: 'Note' }, STAGE);
            yield* type('ab');
            yield* paste('cd');
            assert.include(yield* frame, 'Note:abcd');
        }),
    );

    it.live(
        'clicks the content below the overlay host while no overlay is open',
        Effect.fnUntraced(function* () {
            const { frame, click } = yield* TuiHarness.mount(Draft, { label: 'Note' }, STAGE);
            yield* click(1, 1);
            assert.include(yield* frame, 'Note:clicked');
        }),
    );

    it.live(
        'captures the resized terminal',
        Effect.fnUntraced(function* () {
            const { spans, resize } = yield* TuiHarness.mount(Draft, { label: 'Note' }, STAGE);
            yield* resize(50, 6);
            const { cols, rows } = yield* spans;
            assert.deepStrictEqual({ cols, rows }, { cols: 50, rows: 6 });
        }),
    );
});
