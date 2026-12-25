import { OpenTuiPlay, TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import { TuiHost } from '@rasm/tui/host';
import { TuiOverlay } from '@rasm/tui/overlay';
import { Context, Effect, Layer } from 'effect';
import { type Play, TestHost } from 'effect/ui/testing';
import { keyStroke } from '#/key-stroke';

// --- [OPERATIONS] ----------------------------------------------------------------------

const headlessApp = <Model, Msg, Events, Props, R>(start: Effect.Effect<OpenTuiPlay.OpenTuiPlay<Model, Msg, Events, Props>, Play.StepError, R>, options: Parameters<typeof TuiHost.layerHeadless>[0]) =>
    TuiHost.layerHeadless(options).pipe(
        Layer.provideMerge(TestOpenTuiEvents.layer),
        Layer.provideMerge(TestHost.layer()),
        Layer.build,
        Effect.orDie,
        Effect.flatMap(
            Effect.fnUntraced(function* (context) {
                const provide = Effect.provideContext(context);
                const root = yield* provide(start);
                const overlay = yield* provide(OpenTuiPlay.make(TuiOverlay.Root, {}));
                return {
                    root,
                    overlay,
                    provide,
                    events: Context.get(context, TestOpenTuiEvents.TestOpenTuiEvents),
                    press: (key: string) => {
                        const { name, modifiers } = keyStroke(key);
                        return root.pressKey(name, modifiers);
                    },
                };
            }),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { headlessApp };
