import { findPackageJSON } from 'node:module';
import { dirname, join, relative } from 'node:path';
import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { documents } from '@rasm/aftereffects/scripting/declarations.node';
import { checks } from '@rasm/vite/checks';
import { singleExecutable } from '@rasm/vite/single-executable';
import { Array, Effect, FileSystem, Struct } from 'effect';
import Macros from 'unplugin-macros/vite';
import type { Plugin, Rolldown, UserConfigFnPromise } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const listFiles = (fs: FileSystem.FileSystem, root: string, pattern: string) =>
    Effect.map(
        fs.glob(pattern, { root }),
        Array.map((file) => join(root, file)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

export default Effect.fnUntraced(
    function* () {
        const directory = import.meta.dirname;
        const [context, fs] = yield* Effect.all([Effect.context<Effect.Services<typeof documents>>(), FileSystem.FileSystem]);
        const compiler = Effect.map(Effect.fromNullishOr(findPackageJSON(`@typescript/typescript-${process.platform}-${process.arch}`, import.meta.resolve('@typescript/native/package.json'))), (found) => join(dirname(found), 'lib'));
        const assets = Effect.gen(function* () {
            const [vendors, root] = yield* Effect.all([
                Effect.forEach([findPackageJSON('@types/photoshop', import.meta.url), findPackageJSON('@adobe/premierepro', import.meta.url), findPackageJSON('@adobe/cc-ext-uxp-types', import.meta.url), findPackageJSON('indesign-uxp-types', import.meta.url)], (found) => Effect.fromNullishOr(found)),
                compiler,
            ]);
            const [declared, libraries] = yield* Effect.all([Effect.forEach(vendors, (manifest) => listFiles(fs, dirname(manifest), '**/{*.d.ts,package.json}')), listFiles(fs, root, '**/*.d.ts')]);
            const [read, rows] = yield* Effect.all([
                Effect.forEach([...Array.map(Array.flatten(declared), (file) => [relative(directory, file), file] as const), ...Array.map(libraries, (file) => [join('typescript', relative(root, file)), file] as const)], ([fileName, file]) =>
                    fs.readFile(file).pipe(Effect.bindTo('source'), Effect.map(Struct.assign({ fileName }))),
                ),
                documents,
            ]);
            return [...read, { fileName: 'aftereffects.jsonl', source: rows }];
        });
        const declarations = {
            name: 'declarations',
            apply: 'build',
            buildStart(this: Rolldown.PluginContext): Promise<void> {
                return Effect.flatMap(
                    assets,
                    Effect.forEach((asset) => Effect.sync(() => this.emitFile({ type: 'asset', ...asset })), { discard: true }),
                ).pipe(Effect.runPromiseWith(context));
            },
            writeBundle: ({ dir = directory }) => Effect.runPromiseWith(context)(Effect.flatMap(compiler, (root) => fs.copyFile(join(root, 'tsc.original'), join(dir, 'tsc')))),
        } satisfies Plugin;
        return {
            build: { rolldownOptions: { output: { codeSplitting: false } } },
            plugins: [checks(), Macros(), declarations, yield* singleExecutable(join(directory, 'main.ts'), 'server')],
        };
    },
    Effect.provide(layer),
    Effect.runPromise,
) satisfies UserConfigFnPromise;
