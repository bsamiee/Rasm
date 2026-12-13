import { events } from '@rasm/premierepro/events';
import { render } from '@rasm/premierepro/render';
import { PremierePro } from '@rasm/premierepro/scripting/application';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

UxpPlugin.serve({
    layer: Layer.effect(PremierePro, PremierePro.make),
    connect: (manifest) =>
        UxpPeer.connect(manifest, {
            application: UxpHost.application,
            group: UxpPeer.Evaluate.merge(UxpPeer.Render),
            handlers: Layer.merge(
                UxpPeer.Evaluate.layer(PremierePro.execute),
                UxpPeer.Render.layer((target) => UxpHost.renderFile((file) => render(target, file))),
            ),
            events,
        }),
}).pipe(Effect.runFork);
