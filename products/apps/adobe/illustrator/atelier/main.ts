import { render } from '@rasm/illustrator/render';
import { Illustrator, illustratorLayer } from '@rasm/illustrator/scripting/application';
import { toolbar } from '@rasm/illustrator/workspace/toolbar';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin, dial } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const described = InterfaceDescription.serve(InterfaceDescription.fromToolbar(toolbar));

UxpPlugin.serve({
    layer: dial({
        application: Illustrator.application,
        group: UxpPeer.Evaluate.merge(UxpPeer.Render, InterfaceDescription.Rpcs),
        handlers: Layer.mergeAll(
            UxpPeer.Evaluate.layer(Illustrator.execute),
            UxpPeer.Render.layer((target) => UxpHost.renderFile((file) => render(target, file))),
            described.handlers,
        ),
        events: described.pointer,
        dialogs: Illustrator.suppressDialogs,
    }).pipe(Layer.provide(illustratorLayer)),
    commands: { atelier: Effect.void },
});
