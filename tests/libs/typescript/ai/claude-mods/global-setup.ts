import { globSync } from 'node:fs';
import { join, parse } from 'node:path';
import { modVite } from '@rasm/claude-mods/plugin/vite.node';
import { build, type InlineConfig } from 'vite';
import type { TestProject } from 'vitest/node';

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly plugins: string;
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const setup = async (project: TestProject) => {
    const bundle = (plugin: string, options: InlineConfig) => build({ ...options, configFile: false, root: join(import.meta.dirname, plugin), logLevel: 'silent', build: { outDir: join(project.tmpDir, plugin), emptyOutDir: true, ...options.build } });
    const cases = globSync('sample-plugin/tests/*.test.ts', { cwd: import.meta.dirname }).map((file) => [parse(file).name, join(import.meta.dirname, file)] as const);
    await Promise.all(['sample-plugin', 'shell-plugin'].map((plugin) => bundle(plugin, { plugins: [modVite()] })));
    await bundle('sample-plugin', { build: { emptyOutDir: false, target: 'esnext', minify: false, lib: { entry: Object.fromEntries(cases), formats: ['es'] }, rolldownOptions: { external: ['claude-code/testing'], output: { entryFileNames: 'tests/[name].ts', chunkFileNames: 'tests/[name].js' } } } });
    project.provide('plugins', project.tmpDir);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
