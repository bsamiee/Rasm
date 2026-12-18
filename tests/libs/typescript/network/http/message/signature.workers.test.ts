import { Layer } from 'effect';
import { Digest, Mac, SecureRandom, Signature } from 'effect/crypto';
import { messageSignatures } from '#/message/signature-cases';

// --- [COMPOSITION] ---------------------------------------------------------------------

messageSignatures(Layer.mergeAll(Mac.layerWebCrypto, Signature.layerWebCrypto, Digest.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto)));
