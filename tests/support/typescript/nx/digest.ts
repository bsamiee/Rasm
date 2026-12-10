import { hash } from 'node:crypto';

// --- [OPERATIONS] ----------------------------------------------------------------------

const benchmarkDigest = (content: string): string => hash('sha256', content, 'hex').slice(0, 16);

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchmarkDigest };
