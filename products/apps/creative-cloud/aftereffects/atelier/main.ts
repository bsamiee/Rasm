import { render } from '@rasm/aftereffects/export/frame';
import { AfterEffects, execute, suppressDialogs } from '@rasm/aftereffects/scripting/application';
import { toolbar } from '@rasm/aftereffects/workspace/toolbar';
import { InterfaceDescription } from '@rasm/macos-automation/interface-description';
import { UxpHost, UxpPlugin } from '@rasm/uxp/plugin';
import { Evaluation, Render } from '@rasm/uxp/requests';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const described = InterfaceDescription.serve(InterfaceDescription.tools(toolbar));

UxpPlugin.serve({
    layer: UxpPlugin.dial({
        application: UxpHost.application,
        group: Evaluation.Rpcs.merge(Render.Rpcs, InterfaceDescription.Rpcs),
        handlers: Layer.mergeAll(
            Evaluation.Rpcs.toLayer({ evaluate: ({ code, label }) => Effect.map(execute(code, label), (result) => ({ result })) }),
            Render.Rpcs.toLayer({ render: (request) => UxpHost.renderFile((file) => render(request, file)) }),
            described.handlers,
        ),
        events: described.pointer,
        dialogs: suppressDialogs,
    }).pipe(Layer.provide(AfterEffects.layer)),
});
