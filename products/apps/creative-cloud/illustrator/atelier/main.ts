import { render } from '@rasm/illustrator/export/capture';
import { Illustrator } from '@rasm/illustrator/scripting/application';
import { toolbar } from '@rasm/illustrator/workspace/toolbar';
import { InterfaceDescription } from '@rasm/macos-automation/interface-description';
import { UxpHost, UxpPlugin } from '@rasm/uxp/plugin';
import { Evaluation, Render } from '@rasm/uxp/requests';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const described = InterfaceDescription.serve(InterfaceDescription.tools(toolbar));

UxpPlugin.serve({
    layer: UxpPlugin.dial({
        application: Illustrator.application,
        group: Evaluation.Rpcs.merge(Render.Rpcs, InterfaceDescription.Rpcs),
        handlers: Layer.mergeAll(
            Evaluation.Rpcs.toLayer({ evaluate: ({ code }) => Effect.map(Illustrator.execute(code), (result) => ({ result })) }),
            Render.Rpcs.toLayer({ render: (request) => UxpHost.renderFile((file) => render(request, file)) }),
            described.handlers,
        ),
        events: described.pointer,
        dialogs: Illustrator.suppressDialogs,
    }).pipe(Layer.provide(Illustrator.layer)),
    commands: { atelier: Effect.void },
});
