import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { CliRenderEvents } from '@opentui/core';
import { createTestRenderer } from '@opentui/core/testing';
import { TuiError } from '@rasm/tui/errors';
import { TuiHost } from '@rasm/tui/host';
import { TuiKeymap } from '@rasm/tui/keymap';
import { TuiTheme } from '@rasm/tui/theme';
import { Effect, ErrorReporter, Layer, Result, Schema, String } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { Renderer, UiSchema } from 'effect/ui';
import { renderedApp } from '#/rendered-app';

// --- [OPERATIONS] ----------------------------------------------------------------------

const rows = (frame: string) => frame.trimEnd().split('\n').map(String.trimEnd);

// --- [FIXTURES] ------------------------------------------------------------------------

const EditorMessage = UiSchema.TaggedEnum({ Typed: { text: Schema.String }, Triggered: { action: Schema.String } });

const Input = OpenTui.component({ name: 'Editor', props: Schema.Struct({ focused: Schema.optionalKey(Schema.Boolean) }), model: Schema.Struct({ text: Schema.String, actions: Schema.Array(Schema.String) }), message: EditorMessage }).make({
    init: () => ({ text: '', actions: [] }),
    update: { Typed: ($, { text }) => $.evolve({ text }), Triggered: ($, { action }) => $.evolve({ actions: [...$.model.actions, action] }) },
    subscriptions: () => [
        TuiKeymap.subscribe([
            { on: { key: 'a' }, message: EditorMessage.Triggered({ action: 'printable' }) },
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

const session = Effect.acquireRelease(
    Effect.promise(() => createTestRenderer({ width: 20, height: 6 })),
    (opened) => Effect.promise(() => opened.dispose()),
);

// --- [TESTS] ---------------------------------------------------------------------------

describe('TuiHost', () => {
    it.effect(
        'refuses a terminal that cannot prompt',
        Effect.fnUntraced(
            function* () {
                const failure = yield* TuiHost.run(Input, {}).pipe(Effect.flip);
                assert.instanceOf(failure, TuiError);
                assert.deepStrictEqual({ reason: failure.reason, subject: failure.subject, severity: failure[ErrorReporter.severity] }, { reason: { _tag: 'NotInteractive' }, subject: 'terminal', severity: 'Warn' });
            },
            Effect.provideService(TerminalCapabilities.TerminalCapabilities, { canColor: true, canAnimate: false, canPrompt: false }),
        ),
    );

    it.live(
        'reports a renderer that cannot open with its cause',
        Effect.fnUntraced(
            function* () {
                const { renderer } = yield* session;
                const failure = yield* Layer.build(TuiHost.layer({ renderer: { stdin: renderer.stdin, bufferedOutput: 'memory' } })).pipe(Effect.flip);
                assert.deepStrictEqual({ reason: failure.reason, subject: failure.subject }, { reason: { _tag: 'Unavailable' }, subject: 'terminal' });
                assert.instanceOf(failure.cause, Error);
            },
            Effect.provideService(TerminalCapabilities.TerminalCapabilities, { canColor: true, canAnimate: true, canPrompt: true }),
        ),
    );

    it.live(
        'gives printable keys to a focused input and back to key bindings once it blurs',
        Effect.fnUntraced(function* () {
            const { root, setup, act, frame, press } = yield* renderedApp(Input, { focused: true }, { width: 30, height: 2, bindings: { next: 'ctrl+n' } });
            yield* act(() => setup.mockInput.typeText('a'));
            yield* press('ctrl+n');
            assert.deepStrictEqual(rows(yield* frame), ['a', 'actions:next']);
            root.setProps({ focused: false });
            yield* frame;
            yield* act(() => setup.mockInput.typeText('a'));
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
            const attached = yield* Renderer.mount(Input, {}, renderer.root).pipe(Effect.andThen(settle), Effect.map(listeners), Effect.scoped, Effect.provide(TuiHost.layerRenderer(renderer, { theme: Result.getOrThrow(TuiTheme.of()) })));
            assert.deepStrictEqual([attached, listeners()], [before + 1, before]);
        }),
    );
});
