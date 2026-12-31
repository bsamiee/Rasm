import { join } from 'node:path';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test
    .extend('home', { auto: true }, ({ scratch }) => {
        const home = scratch('xcode-');
        ['HOME', 'CFFIXED_USER_HOME'].forEach((key) => {
            vi.stubEnv(key, home);
        });
        vi.stubEnv('XDG_CONFIG_HOME', join(home, '.config'));
        vi.stubEnv('XDG_CACHE_HOME', join(home, '.cache'));
        return home;
    })
    .extend('installed', ({ workspace }) => workspace.install(import.meta.resolve('@rasm/nx-swift/package.json'), import.meta.resolve('@rasm/nx/package.json')));

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
