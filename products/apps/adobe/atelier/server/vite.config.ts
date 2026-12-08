import { copyFile } from 'node:fs/promises';
import { findPackageJSON } from 'node:module';
import { dirname, join, relative } from 'node:path';
import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { checks } from '@rasm/vite/checks';
import { emitFiles } from '@rasm/vite/emit-files';
import { singleExecutable } from '@rasm/vite/single-executable';
import { Effect } from 'effect';
import Macros from 'unplugin-macros/vite';
import { defineConfig, normalizePath, type Plugin, type Rolldown, withFilter } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MACRO_IMPORT = /(?:^|[^\w$])['"]?type['"]?\s*:\s*['"]macro['"]/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const requirePackageDir = (manifest: string | undefined, specifier: string): string => {
    if (manifest === undefined) {
        throw new Error(`${specifier} resolves to no package.json`);
    }
    return dirname(manifest);
};
const compilerLibDir = (): string => {
    const specifier = `@typescript/typescript-${process.platform}-${process.arch}`;
    return join(requirePackageDir(findPackageJSON(specifier, import.meta.resolve('@typescript/native/package.json')), specifier), 'lib');
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const directory = import.meta.dirname;

const declarations: Plugin = {
    name: 'declarations',
    apply: 'build',
    sharedDuringBuild: true,
    buildStart(this: Rolldown.PluginContext): Promise<void> {
        return Effect.forEach(
            [
                ...['@types/photoshop', '@adobe/premierepro', '@adobe/cc-ext-uxp-types', 'indesign-uxp-types'].map((specifier) => {
                    const root = requirePackageDir(findPackageJSON(specifier, import.meta.url), specifier);
                    return { root, include: ['**/*.d.ts', '**/package.json'], dest: normalizePath(relative(directory, root)) };
                }),
                { root: compilerLibDir(), include: ['**/*.d.ts'], dest: 'typescript' },
            ],
            (options) => emitFiles(this, options),
            { concurrency: 'unbounded', discard: true },
        ).pipe(Effect.provide(layer), Effect.runPromise);
    },
    writeBundle: ({ dir = directory }) => copyFile(join(compilerLibDir(), 'tsc.original'), join(dir, 'tsc')),
};

export default defineConfig({
    plugins: [checks(), withFilter(Macros(), { transform: { id: { include: [/\.[cm]?[jt]sx?$/u], exclude: [/node_modules/u, /\.d\.[cm]?ts$/u] }, code: MACRO_IMPORT } }), declarations, singleExecutable(join(directory, 'main.ts'), 'server')],
});
