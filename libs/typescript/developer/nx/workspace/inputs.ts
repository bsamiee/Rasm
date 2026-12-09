import { existsSync, realpathSync } from 'node:fs';
import { join as joinPath, posix, sep } from 'node:path';
import { env } from 'node:process';
import { readJsonFile, type TargetConfiguration } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import type { RawTsconfigJsonCache } from '@nx/js/internal';
import { Array, Effect, Predicate, Result } from 'effect';
import { isOnDaemon } from 'nx/src/daemon/is-on-daemon';
import { findImports } from 'nx/src/native';
import { paths } from '#/workspace/paths';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATFORM_INPUT = { runtime: 'node -p process.platform+process.arch' } as const;

// --- [SERVICES] ------------------------------------------------------------------------

const packageResolutions = new Map<string, { readonly installed: readonly string[]; readonly packages: readonly string[]; readonly projects: readonly string[] }>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const join = (inputs: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => {
    const [external, kept] = Array.partition(inputs, (entry) => (Predicate.hasProperty(entry, 'externalDependencies') && Array.isArray(entry.externalDependencies) ? Result.succeed(entry.externalDependencies) : Result.fail(entry)));
    const deps = Array.dedupe(external.flat());
    return [...Array.dedupe(kept), ...(deps.length > 0 ? [{ externalDependencies: deps }] : [])];
};

const platform = (namedInputs?: Readonly<Record<string, unknown>>): 'platform' | typeof PLATFORM_INPUT => (namedInputs !== undefined && 'platform' in namedInputs ? 'platform' : PLATFORM_INPUT);

const packages = (input: { readonly workspaceRoot: string; readonly file: string; readonly specifiers: readonly string[]; readonly loaded: readonly string[] }) => {
    const compute = () => {
        const { workspaceRoot, file, specifiers, loaded } = input;
        const scanned = Array.isReadonlyArrayEmpty(loaded) ? [] : findImports({ [paths.library.name]: loaded.map((at) => joinPath(workspaceRoot, at)) }).flatMap((imported) => [...imported.staticImportExpressions, ...imported.dynamicImportExpressions].map((specifier) => [specifier, imported.file] as const));
        const found = [...specifiers.map((specifier) => [specifier, joinPath(workspaceRoot, file)] as const), ...scanned].filter(([specifier]) => !specifier.startsWith('#')).flatMap(([specifier, from]) => Array.fromNullishOr(paths.findManifest(specifier, from)));
        const installed = Array.dedupe(found).filter((at) => at.split(sep).includes('node_modules'));
        const [external, projects] = Array.partition(Array.dedupe(installed.map((at) => realpathSync(at))), (at) => {
            const { name } = readJsonFile<PackageJson>(at);
            return at.split(sep).includes('node_modules') ? Result.succeed(name) : Result.fail(name);
        });
        return { installed, packages: Array.dedupe(external), projects: Array.dedupe(projects) };
    };
    return env['NX_DAEMON_PROCESS'] === 'true' || isOnDaemon() || env['VITEST'] === 'true' ? compute() : packageResolutions.getOrInsertComputed(`${input.workspaceRoot}\0${input.file}\0${input.specifiers.join('\0')}\0${input.loaded.join('\0')}`, compute);
};

const config = Effect.fnUntraced(function* ({
    workspaceRoot,
    root,
    input,
    loaded,
    packages: pkgNames,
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
            (at) => !existsSync(joinPath(workspaceRoot, at)),
        ),
    );
    const extended: string[] = [];
    Array.dedupe(probes.flatMap(([, present]) => Array.take(present, 1))).forEach((tsconfig) =>
        walkTsconfigExtendsChain(
            joinPath(workspaceRoot, tsconfig),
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
            ...Array.difference(Array.dedupe(extended), Array.fromNullishOr(['tsconfig.base.json', 'tsconfig.json'].find((tsconfig) => existsSync(joinPath(workspaceRoot, tsconfig)))))
                .filter(outside)
                .map((at) => ({ json: paths.fileset(at), fields: ['compilerOptions'] })),
            ...(codegen === undefined ? [] : [{ dependentTasksOutputFiles: '**/*', transitive: true }]),
            { externalDependencies: [...pkgNames] },
        ],
        tsconfigs: Array.dedupe([...probes.flatMap(([missing]) => missing), ...extended]).filter(paths.isWorkspacePath),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Inputs = {
    config,
    packages,
    join,
    platform,
    PLATFORM_INPUT,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Inputs };
