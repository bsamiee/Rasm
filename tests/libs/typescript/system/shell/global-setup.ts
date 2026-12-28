import { provideScoped } from '@rasm/testing/provide-scoped';
import { InstalledDialects } from '#/installed-dialects';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const setup = provideScoped('shell', InstalledDialects.probeAll);

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
