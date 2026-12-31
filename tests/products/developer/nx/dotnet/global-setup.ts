import { shareTools } from '@rasm/testing-nx/share-tools';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const setup = shareTools(shareTools.dotnet);

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
