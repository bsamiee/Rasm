import { InterfaceDescription } from '@rasm/macos-automation/interface-description';
import { Notifications } from '@rasm/photoshop/events/notifications';
import { render } from '@rasm/photoshop/export/png';
import { Photoshop } from '@rasm/photoshop/scripting/application';
import { toolbar } from '@rasm/photoshop/workspace/toolbar';
import { UxpHost, UxpPlugin } from '@rasm/uxp/plugin';
import { Evaluation, Render } from '@rasm/uxp/requests';
import { Effect, Layer, Stream } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const described = InterfaceDescription.serve(InterfaceDescription.tools(toolbar));

UxpPlugin.serve({
    layer: UxpPlugin.dial({
        application: Photoshop.application,
        group: Evaluation.Rpcs.merge(Render.Rpcs, InterfaceDescription.Rpcs),
        handlers: Layer.mergeAll(
            Evaluation.Rpcs.toLayer({ evaluate: ({ code, label }) => Effect.map(Photoshop.execute(code, label), (result) => ({ result })) }),
            Render.Rpcs.toLayer({ render: (request) => UxpHost.renderFile((file) => render(request, file)) }),
            described.handlers,
        ),
        events: Stream.merge(Notifications.events, described.pointer),
        dialogs: Photoshop.suppressDialogs,
    }).pipe(Layer.provide(Layer.mergeAll(Notifications.layer, Photoshop.layer))),
});
