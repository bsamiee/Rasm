import { events } from '@rasm/premierepro/events';
import { render } from '@rasm/premierepro/render';
import { PremierePro, premiereProLayer } from '@rasm/premierepro/scripting/application';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin, dial } from '@rasm/uxp/plugin';
import { Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

UxpPlugin.serve({
    layer: dial({
        application: UxpHost.application,
        group: UxpPeer.Evaluate.merge(UxpPeer.Render),
        handlers: Layer.merge(
            UxpPeer.Evaluate.layer(PremierePro.execute),
            UxpPeer.Render.layer((target) => UxpHost.renderFile((file) => render(target, file))),
        ),
        events,
    }).pipe(Layer.provide(premiereProLayer)),
});
