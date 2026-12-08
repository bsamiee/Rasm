import { existsSync, realpathSync } from 'node:fs';
import { join, posix, sep } from 'node:path';
import { env } from 'node:process';
import { readJsonFile } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import type { RawTsconfigJsonCache } from '@nx/js/internal';
import { Array, Effect, Predicate, Record, Result, Schema } from 'effect';
import { findImports } from 'nx/src/native';
import { paths } from '#/paths';

// --- [OPERATIONS] ----------------------------------------------------------------------

const findPackages = ({ workspaceRoot, file, specifiers, loaded }: { readonly workspaceRoot: string; readonly file: string; readonly specifiers: readonly string[]; readonly loaded: readonly string[] }) => {
    const scanned = Array.isReadonlyArrayEmpty(loaded) ? [] : findImports({ [paths.library.name]: loaded.map((at) => join(workspaceRoot, at)) }).flatMap((imported) => [...imported.staticImportExpressions, ...imported.dynamicImportExpressions].map((specifier) => [specifier, imported.file] as const));
    const found = [...specifiers.map((specifier) => [specifier, join(workspaceRoot, file)] as const), ...scanned].filter(([specifier]) => !specifier.startsWith('#')).flatMap(([specifier, from]) => Array.fromNullishOr(paths.findManifest(specifier, from)));
    const installed = Array.dedupe(found).filter((at) => at.split(sep).includes('node_modules'));
    const [packages, projects] = Array.partition(Array.dedupe(installed.map((at) => realpathSync(at))), (at) => {
        const { name } = readJsonFile<PackageJson>(at);
        return at.split(sep).includes('node_modules') ? Result.succeed(name) : Result.fail(name);
    });
    return { installed, packages: Array.dedupe(packages), projects: Array.dedupe(projects) };
};

const configInputs = Effect.fnUntraced(function* ({
    workspaceRoot,
    root,
    input,
    loaded,
    packages,
    folders = [root],
    codegen,
    jsonCache = new Map(),
}: {
    readonly workspaceRoot: string;
    readonly root: string;
    readonly input: string;
    readonly loaded: readonly string[];
    readonly packages: readonly string[];
    readonly folders?: readonly string[];
    readonly codegen?: string;
    readonly jsonCache?: RawTsconfigJsonCache;
}) {
    const [{ walkTsconfigExtendsChain }, { getRootTsConfigFileName }] = yield* Effect.all([Effect.promise(() => import('@nx/js/internal')), Effect.promise(() => import('nx/src/plugins/js/utils/typescript'))]);
    const probes = folders.filter(paths.isWorkspacePath).map((folder) =>
        Array.span(
            paths.ancestorsOrSelf(folder).map((at) => posix.join(at, 'tsconfig.json')),
            (at) => !existsSync(join(workspaceRoot, at)),
        ),
    );
    const extended: string[] = [];
    Array.dedupe(probes.flatMap(([, present]) => Array.take(present, 1))).forEach((config) =>
        walkTsconfigExtendsChain(
            join(workspaceRoot, config),
            (at) => {
                extended.push(paths.relativize(workspaceRoot, at));
                return 'continue';
            },
            { jsonCache },
        ),
    );
    const outside = (at: string) => paths.isWorkspacePath(at) && posix.dirname(at) !== root;
    return {
        dependsOn: Array.fromNullishOr(codegen).flatMap((pattern) => [pattern, `^${pattern}`]),
        inputs: [
            `^${input}`,
            ...loaded.filter(outside).map((at) => paths.fileset(at)),
            ...Array.difference(Array.dedupe(extended), Array.fromNullishOr(getRootTsConfigFileName()))
                .filter(outside)
                .map((at) => ({ json: paths.fileset(at), fields: ['compilerOptions'] })),
            ...Array.fromNullishOr(codegen).map(() => ({ dependentTasksOutputFiles: '**/*', transitive: true })),
            { externalDependencies: [...packages] },
        ],
        tsconfigs: Array.dedupe([...probes.flatMap(([missing]) => missing), ...extended]).filter(paths.isWorkspacePath),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const evaluate = Object.assign(
    Effect.fnUntraced(function* <S extends Schema.Decoder<object>>({
        worker,
        reply,
        task = {},
        fresh = false,
        source,
    }: {
        readonly worker: string;
        readonly reply: S;
        readonly task?: Record.ReadonlyRecord<string, unknown>;
        readonly fresh?: boolean;
        readonly source?: { readonly workspaceRoot: string; readonly file: string };
    }) {
        const { Evaluator } = yield* Effect.promise(() => import('#/evaluator'));
        const call = Evaluator.use((run) => run({ worker, env: Record.filter(env, Predicate.isString), task, ...(source !== undefined && { source: { workspaceRoot: source.workspaceRoot, entry: join(source.workspaceRoot, source.file) } }) }));
        const answer = yield* fresh ? Effect.provide(call, Evaluator.layer({ size: 1 })) : Effect.provideContext(call, yield* Evaluator.pooled.contextEffect);
        const decoded = yield* Schema.decodeUnknownEffect(reply)(answer.value);
        return { ...decoded, loaded: source === undefined ? Array.empty<string>() : Array.dedupe([source.file, ...answer.loaded.map((at) => paths.relativize(source.workspaceRoot, at))]).filter(paths.isWorkspacePath) };
    }),
    { configInputs, findPackages },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
