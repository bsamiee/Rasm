import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Notifications, notificationsLayer } from '@rasm/photoshop/notifications';
import { render } from '@rasm/photoshop/render';
import { Photoshop, photoshopLayer } from '@rasm/photoshop/scripting/application';
import { toolbar } from '@rasm/photoshop/workspace/toolbar';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin, dial } from '@rasm/uxp/plugin';
import { Layer, Stream } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const described = InterfaceDescription.serve(InterfaceDescription.fromToolbar(toolbar));

UxpPlugin.serve({
    layer: dial({
        application: Photoshop.application,
        group: UxpPeer.Evaluate.merge(UxpPeer.Render, InterfaceDescription.Rpcs),
        handlers: Layer.mergeAll(
            UxpPeer.Evaluate.layer(Photoshop.execute),
            UxpPeer.Render.layer((target) => UxpHost.renderFile((file) => render(target, file))),
            described.handlers,
        ),
        events: Stream.merge(Notifications.events, described.pointer),
        dialogs: Photoshop.suppressDialogs,
    }).pipe(Layer.provide(Layer.mergeAll(notificationsLayer, photoshopLayer))),
});
