import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { CliRenderEvents } from '@opentui/core';
import { createTestRenderer } from '@opentui/core/testing';
import { TuiCommands } from '@rasm/tui/commands';
import { TuiError } from '@rasm/tui/errors';
import { TuiHost } from '@rasm/tui/host';
import { TuiQuestion } from '@rasm/tui/overlays/question';
import { TuiTheme } from '@rasm/tui/theme';
import { Effect, ErrorReporter, Formatter, Layer, Number, Result, Schema } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { TestConsole } from 'effect/testing';
import { Renderer } from 'effect/ui';
import { TestApp } from '#/test-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const Editing = new TuiCommands({ prefix: 'editing', table: { cancel: { title: 'Cancel', shortcuts: ['ctrl+c'] } } });

const Page = OpenTui.component({ name: 'Page', props: Schema.Struct({ cancels: Schema.optional(Schema.Boolean) }), model: Schema.Null, message: Schema.Literal('cancelled'), events: Schema.Literal('cancelled') }).make({
    init: () => null,
    update: ($, message) => $.emit(message),
    subscriptions: ({ props }) => [props.cancels === true && Editing.handle({ cancel: { message: 'cancelled' } })],
    view: (h) => h.text('Quarterly report'),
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
                const failure = yield* TuiHost.run(Page, {}).pipe(Effect.flip);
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
        'copies marked text on Ctrl+C, then quits on the next, a dialog open or not',
        Effect.fnUntraced(function* () {
            const { setup, act, press, copied, provide } = yield* TestApp.rendered(Page, {}, { width: 40, height: 12 });
            yield* act(() => setup.mockMouse.drag(0, 0, 8, 0));
            yield* provide(TuiQuestion.ask({ description: 'Leave?', answers: [{ label: 'Stay', value: true }] }).pipe(Effect.forkChild({ startImmediately: true })));
            yield* press('ctrl+c');
            assert.deepStrictEqual([copied(), setup.renderer.isDestroyed], ['Quarterly', false]);
            yield* press('ctrl+c');
            assert.isTrue(setup.renderer.isDestroyed);
        }),
    );

    it.live(
        'leaves Ctrl+C to a command that claims it',
        Effect.fnUntraced(function* () {
            const { setup, press, emitted } = yield* TestApp.rendered(Page, { cancels: true });
            yield* press('ctrl+c');
            assert.deepStrictEqual([emitted(), setup.renderer.isDestroyed], [['cancelled'], false]);
        }),
    );

    it.live.each([
        { mode: 'light', background: '#ffffff', foreground: '#000000' },
        { mode: 'dark', background: '#000000', foreground: '#ffffff' },
    ])(
        'draws text no style names in the color of a $mode theme, and in that of the next one',
        Effect.fnUntraced(function* ({ background, foreground }) {
            const { setup, provide, frame } = yield* TestApp.rendered(Page, {}, { theme: { depth: 24, colors: { defaultBackground: background, defaultForeground: foreground } } });
            const textColors = Effect.map(frame, () => setup.captureSpans().lines.flatMap(({ spans }) => spans.filter(({ text }) => text.includes('Quarterly')).map(({ fg }) => fg.toInts())));
            const expected = (options: Parameters<typeof TuiTheme.of>[0]) => [
                Result.getOrThrow(TuiTheme.of({ depth: 24, ...options }))
                    .color('neutral-text')
                    .toInts(),
            ];
            assert.deepStrictEqual(yield* textColors, expected({ colors: { defaultBackground: background, defaultForeground: foreground } }));
            yield* provide(TuiHost.use(({ setTheme }) => setTheme(Result.getOrThrow(TuiTheme.of({ depth: 24, colors: { defaultBackground: foreground, defaultForeground: background } })))));
            assert.deepStrictEqual(yield* textColors, expected({ colors: { defaultBackground: foreground, defaultForeground: background } }));
        }),
    );

    it.live(
        'logs what a renderer it was given reports, and leaves the renderer once its scope closes',
        Effect.fnUntraced(function* () {
            const { renderer, flush } = yield* session;
            const events = [CliRenderEvents.RENDER_ERROR, CliRenderEvents.HANDLER_ERROR, CliRenderEvents.FRAME_DROPPED, CliRenderEvents.FOCUSED_EDITOR, CliRenderEvents.CAPABILITIES];
            const listeners = () => events.map((event) => renderer.listenerCount(event));
            const initialCounts = listeners();
            const attachedCounts = yield* Renderer.mount(Page, {}, renderer.root).pipe(
                Effect.andThen(Effect.promise(() => flush())),
                Effect.andThen(
                    Effect.sync(() => {
                        renderer.emit(CliRenderEvents.HANDLER_ERROR, { error: new Error('handler broke') });
                        renderer.emit(CliRenderEvents.FRAME_DROPPED, { bytes: 9, limit: 8 });
                    }),
                ),
                Effect.andThen(Effect.yieldNow),
                Effect.map(listeners),
                Effect.scoped,
                Effect.provide(TuiHost.layerRenderer(renderer, { theme: Result.getOrThrow(TuiTheme.of()) })),
            );
            assert.deepStrictEqual(attachedCounts, initialCounts.map(Number.increment));
            assert.deepStrictEqual(listeners(), initialCounts);
            const logOutput = Formatter.format([yield* TestConsole.logLines, yield* TestConsole.errorLines]);
            assert.include(logOutput, 'handler broke');
            assert.include(logOutput, 'frame dropped');
        }, Effect.provide(TestConsole.layer)),
    );
});
