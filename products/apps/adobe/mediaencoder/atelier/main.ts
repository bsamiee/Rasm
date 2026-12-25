import { MediaEncoder } from '@rasm/mediaencoder/application';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve({ layer: Layer.effect(MediaEncoder, MediaEncoder.make), connect: (manifest) => UxpPeer.connect(manifest, { application: UxpHost.application, protocol: [UxpPeer.Evaluate.bind(MediaEncoder.execute)], events: MediaEncoder.events }) }).pipe(Effect.runFork);
