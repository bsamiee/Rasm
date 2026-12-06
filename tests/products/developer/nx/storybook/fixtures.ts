import { it as workspaced } from '@rasm/testing/nx';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced.extend('modules', { auto: true }, ({ workspace }) => {
    workspace.install(import.meta.resolve('@rasm/nx-storybook/package.json'), import.meta.resolve('storybook/package.json'), import.meta.resolve('@storybook/react-vite/package.json'), import.meta.resolve('react/package.json'), import.meta.resolve('react-dom/package.json'), import.meta.resolve('vite/package.json'));
    workspace.write({ 'package.json': '{"name":"repo","type":"module","workspaces":["apps/*","libs/*"]}', 'package-lock.json': '{}' });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
