import { PremierePro } from '@rasm/premierepro/application';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve({
    layer: Layer.effect(PremierePro, PremierePro.make),
    connect: (manifest) => UxpPeer.connect(manifest, { application: UxpHost.application, protocol: [UxpPeer.Evaluate.bind(PremierePro.execute), UxpPeer.Render.bind((target) => UxpHost.renderFile((file) => PremierePro.render(target, file)))], events: PremierePro.events }),
}).pipe(Effect.runFork);
