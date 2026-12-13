import { render } from '@rasm/aftereffects/render';
import { AfterEffects } from '@rasm/aftereffects/scripting/application';
import { toolbar } from '@rasm/aftereffects/toolbar';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const described = InterfaceDescription.serve(InterfaceDescription.fromToolbar(toolbar));

UxpPlugin.serve({
    layer: Layer.effect(AfterEffects, AfterEffects.make),
    connect: (manifest) =>
        UxpPeer.connect(manifest, {
            application: UxpHost.application,
            group: UxpPeer.Evaluate.merge(UxpPeer.Render, InterfaceDescription.Rpcs),
            handlers: Layer.mergeAll(
                UxpPeer.Evaluate.layer(AfterEffects.execute),
                UxpPeer.Render.layer((target) => UxpHost.renderFile((file) => render(target, file))),
                described.handlers,
            ),
            events: described.pointer,
            dialogs: AfterEffects.suppressDialogs,
        }),
}).pipe(Effect.runFork);
