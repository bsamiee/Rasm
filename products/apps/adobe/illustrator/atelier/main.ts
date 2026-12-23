import { render } from '@rasm/illustrator/render';
import { Illustrator } from '@rasm/illustrator/scripting/application';
import { toolbar } from '@rasm/illustrator/workspace/toolbar';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const described = InterfaceDescription.serve(InterfaceDescription.fromToolbar(toolbar));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve({
    layer: Layer.effect(Illustrator, Illustrator.make),
    connect: (manifest) =>
        UxpPeer.connect(manifest, {
            application: Illustrator.application,
            protocol: [UxpPeer.Evaluate.bind(Illustrator.execute), UxpPeer.Render.bind((target) => UxpHost.renderFile((file) => render(target, file))), [InterfaceDescription.Rpcs, described.handlers]],
            events: described.pointer,
            dialogs: Illustrator.suppressDialogs,
        }),
    commands: { atelier: Effect.void },
}).pipe(Effect.runFork);
