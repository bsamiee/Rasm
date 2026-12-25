import { nodeProvider } from '#/node-provider';
import { openInstructionCounter } from '#/open-instruction-counter';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default nodeProvider(openInstructionCounter());
