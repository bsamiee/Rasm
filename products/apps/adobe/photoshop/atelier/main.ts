import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Notifications } from '@rasm/photoshop/notifications';
import { render } from '@rasm/photoshop/render';
import { Photoshop } from '@rasm/photoshop/scripting/application';
import { toolbar } from '@rasm/photoshop/workspace/toolbar';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer, Stream } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const described = InterfaceDescription.serve(InterfaceDescription.fromToolbar(toolbar));

UxpPlugin.serve({
    layer: Notifications.make.pipe(Layer.effect(Notifications), Layer.merge(Layer.effect(Photoshop, Photoshop.make))),
    connect: (manifest) =>
        UxpPeer.connect(manifest, {
            application: Photoshop.application,
            group: UxpPeer.Evaluate.merge(UxpPeer.Render, InterfaceDescription.Rpcs),
            handlers: Layer.mergeAll(
                UxpPeer.Evaluate.layer(Photoshop.execute),
                UxpPeer.Render.layer((target) => UxpHost.renderFile((file) => render(target, file))),
                described.handlers,
            ),
            events: Stream.merge(Notifications.events, described.pointer),
            dialogs: Photoshop.suppressDialogs,
        }),
}).pipe(Effect.runFork);
