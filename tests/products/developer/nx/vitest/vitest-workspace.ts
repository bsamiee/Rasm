import { Workspace } from '@rasm/testing-nx/workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('installed', { auto: true }, ({ workspace }) => workspace.install(import.meta.resolve('vitest/package.json'), import.meta.resolve('vite/package.json'), import.meta.resolve('@vitest/browser-playwright/package.json')));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
