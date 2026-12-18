import { TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import { createTestKeymap } from '@opentui/keymap/testing';
import { KeyMap } from '@rasm/tui/keymap';
import { Overlay } from '@rasm/tui/overlay';
import { Effect, Function, Layer } from 'effect';
import { AtomRegistry } from 'effect/reactivity';

// --- [COMPOSITION] ---------------------------------------------------------------------

const overlayLayer = Layer.effect(Overlay, Overlay.make({ size: { width: 40, height: 20 }, focused: Function.constNull })).pipe(
    Layer.provideMerge(
        Layer.effect(
            KeyMap,
            Effect.acquireRelease(
                Effect.sync(() => createTestKeymap({ defaultKeys: true })),
                ({ cleanup }) => Effect.sync(cleanup),
            ).pipe(Effect.flatMap(({ keymap }) => KeyMap.make({ keymap, typing: { get: Function.constFalse, subscribe: () => Function.constVoid } }))),
        ),
    ),
    Layer.provideMerge(Layer.mergeAll(AtomRegistry.layer, TestOpenTuiEvents.layer)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { overlayLayer };
