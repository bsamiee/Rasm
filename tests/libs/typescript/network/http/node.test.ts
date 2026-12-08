import { layer } from '@effect/platform-node/NodeCrypto';
import { messageSignatures } from '#/message-signature';

// --- [COMPOSITION] ---------------------------------------------------------------------

messageSignatures(layer);
