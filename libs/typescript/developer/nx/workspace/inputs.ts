import { existsSync, realpathSync } from 'node:fs';
import { join, posix, sep } from 'node:path';
import { env } from 'node:process';
import { readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { hashObject, type PackageJson } from '@nx/devkit/internal';
import type { RawTsconfigJsonCache } from '@nx/js/internal';
import { Array, Effect, Function, Option, Predicate, Record, Result, Struct } from 'effect';
import { isOnDaemon } from 'nx/src/daemon/is-on-daemon';
import { findImports } from 'nx/src/native';
import { paths } from '#/workspace/paths';

// --- [TYPES] ---------------------------------------------------------------------------

type PackageEdge = readonly [specifier: string, from: string];

type PackageClosure = {
    readonly workspace: readonly { readonly name: string; readonly root: string }[];
    readonly packages: readonly string[];
    readonly installed: readonly string[];
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATFORM_INPUT = { runtime: 'node -p process.platform+process.arch' } as const;

// --- [SERVICES] ------------------------------------------------------------------------

const packageResolutions = new Map<string, { readonly installed: readonly string[]; readonly packages: readonly string[]; readonly projects: readonly string[] }>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const walkPackages = ({ workspaceRoot, pending, seen, acc }: { readonly workspaceRoot: string; readonly pending: readonly PackageEdge[]; readonly seen: ReadonlySet<string>; readonly acc: PackageClosure }): PackageClosure => {
    const entries = Array.dedupeWith(
        Array.filterMap(pending, ([specifier, from]) =>
            !specifier.startsWith('#') && !specifier.startsWith('node:') && !specifier.startsWith('.')
                ? Result.fromNullishOr(paths.findManifest(specifier, from), Function.constVoid).pipe(
                      Result.map((manifestPath) => {
                          const real = realpathSync(manifestPath);
                          const rel = paths.relativize(workspaceRoot, real);
                          return { manifestPath, real, rel, isWorkspace: paths.isWorkspacePath(rel) };
                      }),
                  )
                : Result.failVoid,
        ).filter(({ real }) => !seen.has(real)),
        (left, right) => left.real === right.real,
    );
    return Array.match(entries, {
        onEmpty: () => ({
            workspace: acc.workspace,
            packages: Array.dedupe(acc.packages),
            installed: Array.dedupe(acc.installed),
        }),
        onNonEmpty: (fresh) => {
            const loaded = fresh.map((entry) => ({ ...entry, manifest: readJsonFile<PackageJson>(entry.real) }));
            const workspaceEntries = loaded.filter(({ isWorkspace }) => isWorkspace);
            const nextPending = workspaceEntries.flatMap(({ real, manifest }) => Record.keys(manifest.dependencies ?? {}).map((dep): PackageEdge => [dep, real]));
            return walkPackages({
                workspaceRoot,
                pending: nextPending,
                seen: new Set([...seen, ...fresh.map(Struct.get('real'))]),
                acc: {
                    workspace: [...acc.workspace, ...workspaceEntries.map(({ rel, manifest }) => ({ name: manifest.name, root: posix.dirname(rel) }))],
                    packages: [...acc.packages, ...loaded.filter(({ isWorkspace }) => !isWorkspace).map(({ manifest }) => manifest.name)],
                    installed: [...acc.installed, ...fresh.map(Struct.get('manifestPath')).filter((at) => at.split(sep).includes('node_modules'))],
                },
            });
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Inputs = {
    config: Effect.fnUntraced(function* ({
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
        const { walkTsconfigExtendsChain } = yield* Effect.promise(() => import('@nx/js/internal'));
        const probes = folders.filter(paths.isWorkspacePath).map((folder) =>
            Array.span(
                paths.ancestorsOrSelf(folder).map((at) => posix.join(at, 'tsconfig.json')),
                (at) => !existsSync(join(workspaceRoot, at)),
            ),
        );
        const extended: string[] = [];
        Array.dedupe(probes.flatMap(([, present]) => Array.take(present, 1))).forEach((tsconfig) =>
            walkTsconfigExtendsChain(
                join(workspaceRoot, tsconfig),
                (at) => {
                    extended.push(paths.relativize(workspaceRoot, at));
                    return 'continue';
                },
                { jsonCache },
            ),
        );
        const outside = (at: string) => paths.isWorkspacePath(at) && posix.dirname(at) !== root;
        return {
            dependsOn: codegen === undefined ? [] : [codegen, `^${codegen}`],
            inputs: [
                `^${input}`,
                ...loaded.filter(outside).map((at) => paths.fileset(at)),
                ...Array.difference(Array.dedupe(extended), Array.fromNullishOr(['tsconfig.base.json', 'tsconfig.json'].find((tsconfig) => existsSync(join(workspaceRoot, tsconfig)))))
                    .filter(outside)
                    .map((at) => ({ json: paths.fileset(at), fields: ['compilerOptions'] })),
                ...(codegen === undefined ? [] : [{ dependentTasksOutputFiles: '**/*', transitive: true }]),
                { externalDependencies: [...packages] },
            ],
            tsconfigs: Array.dedupe([...probes.flatMap(([missing]) => missing), ...extended]).filter(paths.isWorkspacePath),
        };
    }),
    imports: (input: { readonly workspaceRoot: string; readonly file: string; readonly specifiers?: readonly string[] }) => {
        const at = join(input.workspaceRoot, input.file);
        const [found] = findImports({ [paths.library.name]: [at] });
        const empty: PackageClosure = { workspace: [], packages: [], installed: [] };
        const staticSpecs = [...(input.specifiers ?? []), ...(found?.staticImportExpressions ?? [])];
        const dynamicSpecs = found?.dynamicImportExpressions ?? [];
        return {
            static: walkPackages({
                workspaceRoot: input.workspaceRoot,
                pending: staticSpecs.map((spec): PackageEdge => [spec, at]),
                seen: new Set(),
                acc: empty,
            }),
            dynamic: Array.filterMap(dynamicSpecs, (spec) => {
                const closure = walkPackages({ workspaceRoot: input.workspaceRoot, pending: [[spec, at]], seen: new Set(), acc: empty });
                return Array.head(closure.workspace).pipe(
                    Option.map(({ name }) => ({ name, ...closure })),
                    Result.fromOption(Function.constVoid),
                );
            }),
        };
    },
    packages: (input: { readonly workspaceRoot: string; readonly file: string; readonly specifiers: readonly string[]; readonly loaded: readonly string[] }) => {
        const compute = () => {
            const { workspaceRoot, file, specifiers, loaded } = input;
            const scanned = Array.isReadonlyArrayEmpty(loaded) ? [] : findImports({ [paths.library.name]: loaded.map((at) => join(workspaceRoot, at)) }).flatMap((imported) => [...imported.staticImportExpressions, ...imported.dynamicImportExpressions].map((specifier) => [specifier, imported.file] as const));
            const found = [...specifiers.map((specifier) => [specifier, join(workspaceRoot, file)] as const), ...scanned].filter(([specifier]) => !specifier.startsWith('#')).flatMap(([specifier, from]) => Array.fromNullishOr(paths.findManifest(specifier, from)));
            const installed = Array.dedupe(found).filter((at) => at.split(sep).includes('node_modules'));
            const [external, projects] = Array.partition(Array.dedupe(installed.map((at) => realpathSync(at))), (at) => {
                const { name } = readJsonFile<PackageJson>(at);
                return at.split(sep).includes('node_modules') ? Result.succeed(name) : Result.fail(name);
            });
            return { installed, packages: Array.dedupe(external), projects: Array.dedupe(projects) };
        };
        return env['NX_DAEMON_PROCESS'] === 'true' || isOnDaemon() || env['VITEST'] === 'true' ? compute() : packageResolutions.getOrInsertComputed(hashObject(input), compute);
    },
    join: (inputs: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => {
        const [external, kept] = Array.partition(inputs, (entry) => (Predicate.hasProperty(entry, 'externalDependencies') && Array.isArray(entry.externalDependencies) ? Result.succeed(entry.externalDependencies) : Result.fail(entry)));
        const deps = Array.dedupe(external.flat());
        return [...Array.dedupe(kept), ...(deps.length > 0 ? [{ externalDependencies: deps }] : [])];
    },
    platform: (namedInputs?: Readonly<Record<string, unknown>>): 'platform' | typeof PLATFORM_INPUT => (namedInputs !== undefined && 'platform' in namedInputs ? 'platform' : PLATFORM_INPUT),
    PLATFORM_INPUT,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Inputs };
