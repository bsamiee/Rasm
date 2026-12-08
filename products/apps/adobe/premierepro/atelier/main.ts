import { events } from '@rasm/premierepro/events/project';
import { render } from '@rasm/premierepro/export/frame';
import { Premiere } from '@rasm/premierepro/scripting/application';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

UxpPlugin.serve({
    layer: UxpPlugin.dial({
        application: UxpHost.application,
        group: UxpPeer.Evaluate.merge(UxpPeer.Render),
        handlers: Layer.merge(UxpPeer.Evaluate.toLayer({ evaluate: ({ code }) => Effect.map(Premiere.execute(code), (result) => ({ result })) }), UxpPeer.Render.toLayer({ render: ({ target }) => UxpHost.renderFile((file) => render(target, file)) })),
        events,
    }).pipe(Layer.provide(Premiere.layer)),
});
