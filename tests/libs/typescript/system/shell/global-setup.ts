import { provideScoped } from '@rasm/testing/provide-scoped';
import { InstalledDialects } from '#/installed-dialects';

// --- [COMPOSITION] ---------------------------------------------------------------------

const setup = provideScoped('dialects', InstalledDialects.probeAll);

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
