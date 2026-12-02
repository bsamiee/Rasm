import { events } from '@rasm/mediaencoder/events/queue';
import { execute, MediaEncoder } from '@rasm/mediaencoder/scripting/application';
import { UxpHost, UxpPlugin } from '@rasm/uxp/plugin';
import { Evaluation } from '@rasm/uxp/requests';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

UxpPlugin.serve({
    layer: UxpPlugin.dial({
        application: UxpHost.application,
        group: Evaluation.Rpcs,
        handlers: Evaluation.Rpcs.toLayer({ evaluate: ({ code }) => Effect.map(execute(code), (result) => ({ result })) }),
        events,
    }).pipe(Layer.provide(MediaEncoder.layer)),
});
