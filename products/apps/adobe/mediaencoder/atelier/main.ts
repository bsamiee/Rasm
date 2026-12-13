import { events } from '@rasm/mediaencoder/events';
import { MediaEncoder, mediaEncoderLayer } from '@rasm/mediaencoder/scripting/application';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin, dial } from '@rasm/uxp/plugin';
import { Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

UxpPlugin.serve({
    layer: dial({
        application: UxpHost.application,
        group: UxpPeer.Evaluate,
        handlers: UxpPeer.Evaluate.layer(MediaEncoder.execute),
        events,
    }).pipe(Layer.provide(mediaEncoderLayer)),
});
