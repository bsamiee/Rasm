import { events } from '@rasm/mediaencoder/events';
import { MediaEncoder } from '@rasm/mediaencoder/scripting/application';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

UxpPlugin.serve({
    layer: Layer.effect(MediaEncoder, MediaEncoder.make),
    connect: (manifest) =>
        UxpPeer.connect(manifest, {
            application: UxpHost.application,
            group: UxpPeer.Evaluate,
            handlers: UxpPeer.Evaluate.layer(MediaEncoder.execute),
            events,
        }),
}).pipe(Effect.runFork);
