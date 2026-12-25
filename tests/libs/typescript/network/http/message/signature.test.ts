import { layer } from '@effect/platform-node/NodeCrypto';
import { signatureCases } from '#/message/signature-cases';

// --- [TESTS] ---------------------------------------------------------------------------

signatureCases(layer);
