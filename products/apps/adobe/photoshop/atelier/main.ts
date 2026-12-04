import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Notifications } from '@rasm/photoshop/events/notifications';
import { render } from '@rasm/photoshop/export/png';
import { Photoshop } from '@rasm/photoshop/scripting/application';
import { toolbar } from '@rasm/photoshop/workspace/toolbar';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer, Stream } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const described = InterfaceDescription.serve(InterfaceDescription.fromToolbar(toolbar));

UxpPlugin.serve({
    layer: UxpPlugin.dial({
        application: Photoshop.application,
        group: UxpPeer.Evaluate.merge(UxpPeer.Render, InterfaceDescription.Rpcs),
        handlers: Layer.mergeAll(UxpPeer.Evaluate.toLayer({ evaluate: ({ code, label }) => Effect.map(Photoshop.execute(code, label), (result) => ({ result })) }), UxpPeer.Render.toLayer({ render: ({ target }) => UxpHost.renderFile((file) => render(target, file)) }), described.handlers),
        events: Stream.merge(Notifications.events, described.pointer),
        dialogs: Photoshop.suppressDialogs,
    }).pipe(Layer.provide(Layer.mergeAll(Notifications.layer, Photoshop.layer))),
});
