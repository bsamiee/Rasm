import { events } from '@rasm/premierepro/events/project';
import { render } from '@rasm/premierepro/export/frame';
import { execute, Premiere } from '@rasm/premierepro/scripting/application';
import { UxpHost, UxpPlugin } from '@rasm/uxp/plugin';
import { Evaluation, Render } from '@rasm/uxp/requests';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

UxpPlugin.serve({
    layer: UxpPlugin.dial({
        application: UxpHost.application,
        group: Evaluation.Rpcs.merge(Render.Rpcs),
        handlers: Layer.merge(Evaluation.Rpcs.toLayer({ evaluate: ({ code }) => Effect.map(execute(code), (result) => ({ result })) }), Render.Rpcs.toLayer({ render: (request) => UxpHost.renderFile((file) => render(request, file)) })),
        events,
    }).pipe(Layer.provide(Premiere.layer)),
});
