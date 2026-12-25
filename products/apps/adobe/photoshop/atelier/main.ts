import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Photoshop } from '@rasm/photoshop/application';
import { toolbar } from '@rasm/photoshop/toolbar';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer, Stream } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const described = InterfaceDescription.serve(InterfaceDescription.fromToolbar(toolbar));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve({
    layer: Layer.effect(Photoshop, Photoshop.make),
    connect: (manifest) =>
        UxpPeer.connect(manifest, {
            application: Photoshop.application,
            protocol: [UxpPeer.Evaluate.bind(Photoshop.execute), UxpPeer.Render.bind((target) => UxpHost.renderFile((file) => Photoshop.render(target, file))), [InterfaceDescription.Rpcs, described.handlers]],
            events: Stream.merge(Photoshop.events, described.pointer),
            dialogs: Photoshop.suppressDialogs,
        }),
}).pipe(Effect.runFork);
