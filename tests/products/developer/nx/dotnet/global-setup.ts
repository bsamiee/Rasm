import { shareTools } from '@rasm/testing-nx/share-tools';

// --- [COMPOSITION] ---------------------------------------------------------------------

const setup = shareTools(shareTools.dotnet);

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
