import { nodeProvider } from '#/node-provider';
import { openInstructions } from '#/open-instructions';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default nodeProvider(openInstructions());
