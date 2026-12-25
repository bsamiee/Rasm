import { AfterEffects } from '@rasm/aftereffects/application';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const described = InterfaceDescription.serve(AfterEffects.interface);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve({
    layer: Layer.effect(AfterEffects, AfterEffects.make),
    connect: (manifest) =>
        UxpPeer.connect(manifest, {
            application: UxpHost.application,
            protocol: [UxpPeer.Evaluate.bind(AfterEffects.execute), UxpPeer.Render.bind((target) => UxpHost.renderFile((file) => AfterEffects.render(target, file))), [InterfaceDescription.Rpcs, described.handlers]],
            events: described.pointer,
            dialogs: AfterEffects.suppressDialogs,
        }),
}).pipe(Effect.runFork);
