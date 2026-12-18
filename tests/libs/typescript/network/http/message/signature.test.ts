import { layer } from '@effect/platform-node/NodeCrypto';
import { messageSignatures } from '#/message/signature-cases';

// --- [COMPOSITION] ---------------------------------------------------------------------

messageSignatures(layer);
