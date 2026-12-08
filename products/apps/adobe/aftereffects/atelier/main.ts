import { render } from '@rasm/aftereffects/export/frame';
import { AfterEffects } from '@rasm/aftereffects/scripting/application';
import { toolbar } from '@rasm/aftereffects/workspace/toolbar';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const described = InterfaceDescription.serve(InterfaceDescription.fromToolbar(toolbar));

UxpPlugin.serve({
    layer: UxpPlugin.dial({
        application: UxpHost.application,
        group: UxpPeer.Evaluate.merge(UxpPeer.Render, InterfaceDescription.Rpcs),
        handlers: Layer.mergeAll(UxpPeer.Evaluate.toLayer({ evaluate: ({ code, label }) => Effect.map(AfterEffects.execute(code, label), (result) => ({ result })) }), UxpPeer.Render.toLayer({ render: ({ target }) => UxpHost.renderFile((file) => render(target, file)) }), described.handlers),
        events: described.pointer,
        dialogs: AfterEffects.suppressDialogs,
    }).pipe(Layer.provide(AfterEffects.layer)),
});
