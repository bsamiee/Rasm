import { OpenTuiPlay, TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import type { KeyLike } from '@opentui/keymap';
import { createTestKeymap } from '@opentui/keymap/testing';
import { Context, Effect, Function, Layer, Struct } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { type Play, TestHost } from 'effect/ui/testing';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { keyStrokes } from '#/testing/key-strokes';
import { TuiTheme } from '#/theme';

// --- [OPERATIONS] ----------------------------------------------------------------------

const playTui = Effect.fnUntraced(function* <Model, Msg, Events, Props, R>(
    start: Effect.Effect<OpenTuiPlay.OpenTuiPlay<Model, Msg, Events, Props>, Play.StepError, R>,
    { width, height, theme, bindings, leader, ...scheduler }: NonNullable<Parameters<typeof TestHost.layer>[0]> & Pick<Parameters<typeof TuiKeymap.make>[0], 'bindings' | 'leader'> & { readonly width: number; readonly height: number; readonly theme?: Parameters<typeof TuiTheme.of>[0] },
) {
    const { keymap, host: keyboard } = yield* Effect.acquireRelease(
        Effect.sync(() => createTestKeymap({ defaultKeys: true })),
        ({ cleanup }) => Effect.sync(cleanup),
    );
    const styled = yield* TuiTheme.of(theme).pipe(Effect.fromResult, Effect.orDie);
    const context = yield* Layer.build(
        Layer.mergeAll(TuiOverlay.layer({ size: { width, height }, focused: Function.constNull }), Layer.effectDiscard(AtomRegistry.AtomRegistry.useSync((registry) => registry.set(TuiTheme.atom, styled)))).pipe(
            Layer.provideMerge(TuiKeymap.layer({ keymap, bindings, leader, typing: { get: Function.constFalse, subscribe: () => Function.constVoid } })),
            Layer.provideMerge(Layer.mergeAll(TestOpenTuiEvents.layer, AtomRegistry.layer, TestHost.layer(scheduler))),
        ),
    );
    const provide = Effect.provideContext(context);
    const host = Context.get(context, TestOpenTuiEvents.TestOpenTuiHost);
    host.rect({ x: 0, y: 0, width, height });
    const root = yield* provide(start);
    const overlay = yield* provide(OpenTuiPlay.make(TuiOverlay.Host, {}));
    return {
        root,
        overlay,
        provide,
        host,
        events: Context.get(context, TestOpenTuiEvents.TestOpenTuiEvents),
        press: (key: KeyLike) => keyStrokes(keymap, key).pipe(Effect.flatMap(Effect.forEach((stroke) => Effect.suspend(() => (keyboard.press(stroke.name, stroke).defaultPrevented ? provide(TestHost.settle) : root.pressKey(stroke.name, Struct.pick(stroke, ['ctrl', 'shift', 'meta'])))), { discard: true }))),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { playTui };
