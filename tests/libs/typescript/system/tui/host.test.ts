import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { CliRenderEvents } from '@opentui/core';
import { createTestRenderer } from '@opentui/core/testing';
import { TuiError } from '@rasm/tui/errors';
import { TuiHarness } from '@rasm/tui/harness';
import { TuiHost } from '@rasm/tui/host';
import { KeyMap } from '@rasm/tui/keymap';
import { Theme } from '@rasm/tui/theme';
import { Effect, ErrorReporter, Option, Schema, String } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { Renderer, Route, RouterStack, UiSchema } from 'effect/ui';

// --- [MODELS] --------------------------------------------------------------------------

const Routes = Route.union({ Home: Route.make('/') });

const EditorMessage = UiSchema.TaggedEnum({ Typed: { text: Schema.String }, Triggered: { action: Schema.String } });

const Input = OpenTui.component({ name: 'Editor', props: Schema.Struct({ focused: Schema.optionalKey(Schema.Boolean) }), model: Schema.Struct({ text: Schema.String, actions: Schema.Array(Schema.String) }), message: EditorMessage }).make({
    init: () => ({ text: '', actions: [] }),
    update: { Typed: ($, { text }) => $.evolve({ text }), Triggered: ($, { action }) => $.evolve({ actions: [...$.model.actions, action] }) },
    subscriptions: () => [
        KeyMap.subscribe([
            { on: { chord: 'a' }, message: EditorMessage.Triggered({ action: 'printable' }) },
            { on: 'next', message: EditorMessage.Triggered({ action: 'next' }) },
        ]),
    ],
    view: (h, { text, actions }) =>
        h.box.style({ flexDirection: 'column' }).children(
            h.input
                .style({ width: 12 })
                .focused(h.props.focused ?? true)
                .value(text)
                .on('input', ({ value }) => EditorMessage.Typed({ text: value })),
            h.text(`actions:${actions.join(',')}`),
        ),
});

const StackView = OpenTui.component({ name: 'StackView', props: Schema.Struct({ stack: RouterStack.Stack(Routes) }), model: Schema.Null, message: Schema.Never }).make({ init: () => null, update: ($) => $.model, view: (h) => h.text('stack') });

// --- [OPERATIONS] ----------------------------------------------------------------------

const session = Effect.acquireRelease(
    Effect.promise(() => createTestRenderer({ width: 20, height: 6 })),
    (opened) => Effect.promise(() => opened.dispose()),
);

const rows = (frame: string) => frame.trimEnd().split('\n').map(String.trimEnd);

// --- [TESTS] ---------------------------------------------------------------------------

describe('TuiHost', () => {
    it.effect.each([
        { name: 'run', refusal: Effect.flip(TuiHost.run(Input, {})) },
        { name: 'runStack', refusal: Effect.flip(TuiHost.runStack(StackView, Routes)) },
    ])(
        'refuses a terminal that cannot prompt in $name',
        Effect.fnUntraced(
            function* ({ refusal }) {
                const failure = yield* refusal;
                assert.instanceOf(failure, TuiError);
                assert.deepStrictEqual({ reason: failure.reason, subject: failure.subject, severity: failure[ErrorReporter.severity] }, { reason: { _tag: 'NotInteractive' }, subject: 'terminal', severity: 'Warn' });
            },
            Effect.provideService(TerminalCapabilities.TerminalCapabilities, { canColor: true, canAnimate: false, canPrompt: false }),
        ),
    );

    it.live(
        'reports a renderer that cannot open with its cause',
        Effect.fnUntraced(function* () {
            const { renderer } = yield* session;
            const failure = yield* TuiHost.open({ stdin: renderer.stdin, bufferedOutput: 'memory' }).pipe(Effect.flip);
            assert.deepStrictEqual({ reason: failure.reason, subject: failure.subject }, { reason: { _tag: 'Unavailable' }, subject: 'terminal' });
            assert.instanceOf(failure.cause, Error);
        }),
    );

    it.live(
        'gives printable keys to a focused input and back to key bindings once it blurs',
        Effect.fnUntraced(function* () {
            const { root, frame, press, type } = yield* TuiHarness.mount(Input, { focused: true }, { width: 30, height: 2, actions: { next: ['ctrl+n'] } });
            yield* type('a');
            yield* press('ctrl+n');
            assert.deepStrictEqual(rows(yield* frame), ['a', 'actions:next']);
            root.setProps({ focused: false });
            yield* frame;
            yield* type('a');
            assert.deepStrictEqual(rows(yield* frame), ['a', 'actions:next,printable']);
        }),
    );

    it.live(
        'detaches from the renderer when its scope closes',
        Effect.fnUntraced(function* () {
            const { renderer, flush } = yield* session;
            const settle = Effect.promise(() => flush());
            const listeners = () => renderer.listenerCount(CliRenderEvents.FOCUSED_EDITOR);
            const before = listeners();
            const attached = yield* Renderer.mount(Input, {}, renderer.root).pipe(Effect.andThen(settle), Effect.map(listeners), Effect.scoped, Effect.provide(TuiHost.layer(renderer, Effect.fromResult(Theme.of({ terminal: Option.none() })))));
            assert.deepStrictEqual([attached, listeners()], [before + 1, before]);
        }),
    );
});
