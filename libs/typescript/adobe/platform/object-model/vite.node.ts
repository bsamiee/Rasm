import { findPackageJSON } from 'node:module';
import { dirname, join, relative } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { emitFiles } from '@rasm/vite/emit-files';
import { Effect, FileSystem, Record } from 'effect';
import { normalizePath, type Plugin } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const compiler = () => Effect.fromNullishOr(findPackageJSON(`@typescript/typescript-${process.platform}-${process.arch}`, import.meta.resolve('@typescript/native/package.json'))).pipe(Effect.map((manifest) => join(dirname(manifest), 'lib')));

// --- [COMPOSITION] ---------------------------------------------------------------------

const typeScriptDeclarations = (packages: Record.ReadonlyRecord<string, readonly string[]>, { from }: { readonly from?: string | URL | undefined } = {}): Plugin[] => [
    emitFiles({
        files: (project) =>
            Effect.all([
                ...Record.collect(packages, (name, declarations) =>
                    Effect.fromNullishOr(findPackageJSON(name, from ?? pathToFileURL(join(project, 'package.json')))).pipe(
                        Effect.map(dirname),
                        Effect.map((root) => ({ root, include: [...declarations, 'package.json'], dest: normalizePath(relative(project, root)) })),
                    ),
                ),
                compiler().pipe(Effect.map((root) => ({ root, include: ['**/*.d.ts'], dest: 'typescript' }))),
            ]),
        consumer: 'server',
    }),
    {
        name: '@rasm/object-model/vite.node',
        apply: 'build',
        sharedDuringBuild: true,
        writeBundle({ dir }) {
            const target = dir ?? this.environment.config.root;
            return Effect.all([compiler(), FileSystem.FileSystem]).pipe(
                Effect.flatMap(([root, fs]) =>
                    Effect.all([fs.copyFile(join(root, 'tsc.original'), join(target, 'tsc')), fs.makeDirectory(join(target, 'typescript'), { recursive: true }).pipe(Effect.andThen(fs.copyFile(join(root, 'lib.d.ts'), join(target, 'typescript', 'lib.d.ts'))))], { concurrency: 'unbounded', discard: true }),
                ),
                Effect.provide(layer),
                Effect.runPromise,
            );
        },
    },
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { typeScriptDeclarations };
