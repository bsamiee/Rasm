import { events } from '@rasm/mediaencoder/events/queue';
import { MediaEncoder } from '@rasm/mediaencoder/scripting/application';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

UxpPlugin.serve({
    layer: UxpPlugin.dial({
        application: UxpHost.application,
        group: UxpPeer.Evaluate,
        handlers: UxpPeer.Evaluate.toLayer({ evaluate: ({ code }) => Effect.map(MediaEncoder.execute(code), (result) => ({ result })) }),
        events,
    }).pipe(Layer.provide(MediaEncoder.layer)),
});
