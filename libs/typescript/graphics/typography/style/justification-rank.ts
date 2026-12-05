import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const JustificationRank = Schema.Natural.annotate({ description: 'Lower ranks take slack first, equal ranks share it by capacity' });

// --- [EXPORTS] -------------------------------------------------------------------------

export { JustificationRank };
