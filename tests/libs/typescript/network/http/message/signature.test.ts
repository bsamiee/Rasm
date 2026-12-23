import { layer } from '@effect/platform-node/NodeCrypto';
import { messageSignatures } from '#/message/signature-cases';

// --- [TESTS] ---------------------------------------------------------------------------

messageSignatures(layer);
