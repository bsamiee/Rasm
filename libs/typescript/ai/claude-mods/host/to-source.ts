import { Predicate } from 'effect';
import type { Prompt } from 'effect/ai';

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSource = ({ mediaType, data }: Pick<Prompt.FilePart, 'data' | 'mediaType'>) => (data instanceof URL ? { type: 'url', url: data.href } : { type: 'base64', media_type: mediaType, data: Predicate.isUint8Array(data) ? data.toBase64() : data });

// --- [EXPORTS] -------------------------------------------------------------------------

export { toSource };
