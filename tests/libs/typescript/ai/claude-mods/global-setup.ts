import { globSync } from 'node:fs';
import { join, parse } from 'node:path';
import { modVite } from '@rasm/claude-mods/plugin/vite.node';
import { build, mergeConfig } from 'vite';
import type { TestProject } from 'vitest/node';

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly plugins: string;
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const setup = async (project: TestProject) => {
    const configure = (plugin: string) => ({ configFile: false, root: join(import.meta.dirname, plugin), logLevel: 'silent', build: { outDir: join(project.tmpDir, plugin), emptyOutDir: true } }) as const;
    const cases = globSync('sample-plugin/tests/*.test.ts', { cwd: import.meta.dirname }).map((file) => [parse(file).name, join(import.meta.dirname, file)] as const);
    await Promise.all(['sample-plugin', 'shell-plugin'].map((plugin) => build(mergeConfig(modVite(), configure(plugin)))));
    await build(
        mergeConfig(configure('sample-plugin'), { build: { emptyOutDir: false, target: 'esnext', minify: false, lib: { entry: Object.fromEntries(cases), formats: ['es'] }, rolldownOptions: { external: ['claude-code/testing'], output: { entryFileNames: 'tests/[name].ts', chunkFileNames: 'tests/[name].js' } } } }),
    );
    project.provide('plugins', project.tmpDir);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
