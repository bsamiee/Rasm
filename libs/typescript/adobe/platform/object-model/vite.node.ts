import { findPackageJSON } from 'node:module';
import { dirname, join, relative } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { emitFiles } from '@rasm/vite/emit-files';
import { Effect, FileSystem, Record } from 'effect';
import { normalizePath, type Plugin, type Rolldown } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const compiler = () => Effect.fromNullishOr(findPackageJSON(`@typescript/typescript-${process.platform}-${process.arch}`, import.meta.resolve('@typescript/native/package.json'))).pipe(Effect.map((manifest) => join(dirname(manifest), 'lib')));

// --- [COMPOSITION] ---------------------------------------------------------------------

const typeScriptDeclarations = (packages: Record.ReadonlyRecord<string, readonly string[]>, { from }: { readonly from?: string | URL | undefined } = {}): Plugin => ({
    name: '@rasm/object-model/vite.node',
    apply: 'build',
    sharedDuringBuild: true,
    buildStart(this: Rolldown.PluginContext): Promise<void> {
        const directory = this.environment.config.root;
        const base = from ?? pathToFileURL(join(directory, 'package.json'));
        return Effect.forEach(
            [
                ...Record.collect(packages, (name, declarations) =>
                    Effect.fromNullishOr(findPackageJSON(name, base)).pipe(
                        Effect.map(dirname),
                        Effect.map((root) => ({ root, include: [...declarations, 'package.json'], dest: normalizePath(relative(directory, root)) })),
                    ),
                ),
                compiler().pipe(Effect.map((root) => ({ root, include: ['**/*.d.ts'], dest: 'typescript' }))),
            ],
            Effect.flatMap((options) => emitFiles(this, options)),
            { concurrency: 'unbounded', discard: true },
        ).pipe(Effect.provide(layer), Effect.runPromise);
    },
    writeBundle({ dir }) {
        const target = dir ?? this.environment.config.root;
        return Effect.all([compiler(), FileSystem.FileSystem]).pipe(
            Effect.flatMap(([root, fs]) => fs.copyFile(join(root, 'tsc.original'), join(target, 'tsc'))),
            Effect.provide(layer),
            Effect.runPromise,
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { typeScriptDeclarations };
