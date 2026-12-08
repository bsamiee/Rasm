import { findPackageJSON } from 'node:module';
import { dirname, join, relative } from 'node:path';
import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { checks } from '@rasm/vite/checks';
import { emitFiles } from '@rasm/vite/emit-files';
import { singleExecutable } from '@rasm/vite/single-executable';
import { Effect, FileSystem } from 'effect';
import Macros from 'unplugin-macros/vite';
import { defineConfig, normalizePath, type Plugin, type Rolldown, withFilter } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MACRO_IMPORT = /(?:^|[^\w$])['"]?type['"]?\s*:\s*['"]macro['"]/u;

// --- [COMPOSITION] ---------------------------------------------------------------------

const directory = import.meta.dirname;

const vendors = [findPackageJSON('@types/photoshop', import.meta.url), findPackageJSON('@adobe/premierepro', import.meta.url), findPackageJSON('@adobe/cc-ext-uxp-types', import.meta.url), findPackageJSON('indesign-uxp-types', import.meta.url)];

const compiler = Effect.fromNullishOr(findPackageJSON(`@typescript/typescript-${process.platform}-${process.arch}`, import.meta.resolve('@typescript/native/package.json'))).pipe(Effect.map((manifest) => join(dirname(manifest), 'lib')));

const declarations: Plugin = {
    name: 'declarations',
    apply: 'build',
    sharedDuringBuild: true,
    buildStart(this: Rolldown.PluginContext): Promise<void> {
        return Effect.forEach(
            [
                ...vendors.map((manifest) =>
                    Effect.fromNullishOr(manifest).pipe(
                        Effect.map(dirname),
                        Effect.map((root) => ({ root, include: ['**/*.d.ts', '**/package.json'], dest: normalizePath(relative(directory, root)) })),
                    ),
                ),
                compiler.pipe(Effect.map((root) => ({ root, include: ['**/*.d.ts'], dest: 'typescript' }))),
            ],
            Effect.flatMap((options) => emitFiles(this, options)),
            { concurrency: 'unbounded', discard: true },
        ).pipe(Effect.provide(layer), Effect.runPromise);
    },
    writeBundle: ({ dir = directory }) =>
        Effect.all([compiler, FileSystem.FileSystem]).pipe(
            Effect.flatMap(([root, fs]) => fs.copyFile(join(root, 'tsc.original'), join(dir, 'tsc'))),
            Effect.provide(layer),
            Effect.runPromise,
        ),
};

export default defineConfig({
    plugins: [checks(), withFilter(Macros(), { transform: { id: { include: [/\.[cm]?[jt]sx?$/u], exclude: [/node_modules/u, /\.d\.[cm]?ts$/u] }, code: MACRO_IMPORT } }), declarations, singleExecutable(join(directory, 'main.ts'), 'server')],
});
