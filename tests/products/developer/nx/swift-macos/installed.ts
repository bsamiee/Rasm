import { test } from '@rasm/testing-nx/xcode-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const installedTest = test.extend('installed', ({ workspace }) => workspace.install(import.meta.resolve('@rasm/nx-swift/package.json'), import.meta.resolve('@rasm/nx/package.json')));

// --- [EXPORTS] -------------------------------------------------------------------------

export { installedTest };
