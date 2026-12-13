import { existsSync, realpathSync } from 'node:fs';
import { createRequire, findPackageJSON } from 'node:module';
import { dirname, extname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import { env } from 'node:process';
import { escapeGlob, normalizePath, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { getDaemonClientEnvGeneration, hashObject, type PackageJson, PluginCache } from '@nx/devkit/internal';
import type { RawTsconfigJsonCache, walkTsconfigExtendsChain } from '@nx/js/internal';
import { Array, Effect, FileSystem, Function, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { isOnDaemon } from 'nx/src/daemon/is-on-daemon';
import { findImports } from 'nx/src/native';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import type { PackageJsonDependencySection } from 'nx/src/utils/package-json';
import { NxError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATFORM_INPUT = { runtime: 'node -p process.platform+process.arch' } as const;

// --- [MODELS] --------------------------------------------------------------------------

class PackageManifest extends Schema.Opaque<PackageManifest>()(
    Schema.Struct({
        name: Schema.NonEmptyString,
        version: Schema.optionalKey(Schema.String),
    }),
) {}

class TsconfigJson extends Schema.Opaque<TsconfigJson>()(
    Schema.Struct({
        files: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
        include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        compilerOptions: Schema.optionalKey(Schema.Struct({ noEmit: Schema.Boolean.pipe(Schema.optionalKey) })),
        references: Schema.Struct({ path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
    }),
) {}

class Dependencies extends Schema.Opaque<Dependencies>()(
    Schema.Struct(Struct.Record(['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] as const satisfies readonly PackageJsonDependencySection[], Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))))),
) {
    static readonly names = (held: Dependencies, collections: readonly PackageJsonDependencySection[] = Struct.keys(Dependencies.fields)): readonly string[] => Array.dedupe(collections.flatMap((collection) => Record.keys(held[collection])));
}

// --- [SERVICES] ------------------------------------------------------------------------

const packageResolutions = new Map<string, { readonly installed: readonly string[]; readonly packages: readonly string[]; readonly projects: readonly string[] }>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const findManifest = UndefinedOr.liftThrowable(findPackageJSON);

const isContained = (relativePath: string): boolean => relativePath === '' || (!isAbsolute(relativePath) && !posix.isAbsolute(relativePath) && relativePath !== '..' && !relativePath.startsWith('../') && !relativePath.startsWith('..\\'));

const normalizeRoot = (root: string): string => posix.normalize(normalizePath(root)).replace(/\/+$/u, '') || '.';

const ancestors = (at: string): readonly string[] =>
    Array.unfold(isAbsolute(at) ? at : normalizeRoot(at), (path) => {
        const parent = (isAbsolute(path) ? dirname : posix.dirname)(path);
        return parent === path ? Option.none() : Option.some([parent, parent] as const);
    });

const ancestorsOrSelf = (at: string): readonly string[] => [at, ...ancestors(at)];

const isWorkspacePath = (relativePath: string): boolean => isContained(relativePath) && !normalizePath(relativePath).split('/').includes('node_modules');

const relativize = (workspaceRoot: string, absolutePath: string): string => normalizePath(relative(workspaceRoot, absolutePath)) || '.';

const fileset = (path: string, ...globs: readonly string[]): string => posix.join('{workspaceRoot}', escapeGlob(path), ...globs);

const dataDirectory = (workspaceRoot: string, ...segments: readonly string[]): string => join(workspaceDataDirectoryForWorkspace(workspaceRoot), ...segments);

const readPackageManifest = (moduleUrl: string): PackageManifest =>
    Option.fromUndefinedOr(findManifest(moduleUrl)).pipe(
        Result.fromOption(() => NxError.of({ _tag: 'Missing', expected: 'package.json' }, moduleUrl)),
        Result.flatMap((manifest) => Schema.decodeUnknownResult(PackageManifest)(createRequire(moduleUrl)(manifest))),
        Result.getOrThrow,
    );

const library = readPackageManifest(import.meta.url);

const freshOnDisk = (): boolean => env['NX_DAEMON_PROCESS'] === 'true' || isOnDaemon() || env['VITEST'] === 'true';

const walkPackages = (workspaceRoot: string, edges: readonly (readonly [specifier: string, from: string])[], seen: ReadonlySet<string> = new Set()): { readonly workspace: readonly { readonly name: string; readonly root: string }[]; readonly packages: readonly string[]; readonly installed: readonly string[] } => {
    const found = Array.dedupeWith(
        edges.filter(([specifier]) => !/^(?:[#.]|node:)/u.test(specifier)).flatMap(([specifier, from]) => Array.fromNullishOr(findManifest(specifier, from)).map((manifestPath) => ({ manifestPath, real: realpathSync(manifestPath) }))),
        (left, right) => left.real === right.real,
    )
        .filter(({ real }) => !seen.has(real))
        .map((entry) => ({ ...entry, rel: relativize(workspaceRoot, entry.real), manifest: readJsonFile<PackageJson>(entry.real) }));
    const [local, external] = Array.partition(found, (entry) => (isWorkspacePath(entry.rel) ? Result.succeed(entry) : Result.fail(entry.manifest.name)));
    const rest = Array.isReadonlyArrayEmpty(local)
        ? { workspace: [], packages: [], installed: [] }
        : walkPackages(
              workspaceRoot,
              local.flatMap(({ real, manifest }) => Record.keys(manifest.dependencies ?? {}).map((dependency) => [dependency, real] as const)),
              seen.union(new Set(found.map(Struct.get('real')))),
          );
    return {
        workspace: [...local.map(({ rel, manifest }) => ({ name: manifest.name, root: posix.dirname(rel) })), ...rest.workspace],
        packages: Array.dedupe([...external, ...rest.packages]),
        installed: Array.dedupe([...found.map(Struct.get('manifestPath')).filter((at) => at.split(sep).includes('node_modules')), ...rest.installed]),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const NxWorkspace = {
    // --- [PATHS]

    MANIFESTS: ['package.json', 'pnpm-workspace.yaml', 'lerna.json'] as const,
    library,
    dataDirectory,
    findManifest,
    isContained,
    isWorkspacePath,
    normalizeRoot,
    ancestors,
    ancestorsOrSelf,
    relativize,
    fileset,
    hasConfig: (folder: string, tool: string): boolean => ['ts', 'mts', 'cts', 'js', 'mjs', 'cjs'].some((extension) => existsSync(join(folder, `${tool}.config.${extension}`))),
    projectAt: (root: string): string => `directory:${escapeGlob(root)}`,
    readPackageManifest,
    benchmarkPaths: (
        { root, name }: { readonly root: string; readonly name?: string | undefined },
        context?: { readonly options: { readonly baselinesPath?: string; readonly ledgerPath?: string }; readonly resolveOutput: (template: string, root: string, projectName?: string) => string },
    ): { readonly baselinesDir?: string; readonly ledgerPath?: string } => ({
        ...Array.findFirst(ancestorsOrSelf(root), (at) => posix.basename(at) === 'benchmarks').pipe(
            Option.map((hub) => ({ baselinesDir: posix.join(hub, 'baselines'), ledgerPath: posix.join(hub, 'ledger/decision.tsv') })),
            Option.getOrUndefined,
        ),
        ...(context?.options.baselinesPath !== undefined && { baselinesDir: context.resolveOutput(context.options.baselinesPath, root, name) }),
        ...(context?.options.ledgerPath !== undefined && { ledgerPath: context.resolveOutput(context.options.ledgerPath, root, name) }),
    }),

    // --- [FILES]

    read: (at: string) =>
        FileSystem.FileSystem.use((fs) => fs.readFileString(at)).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Option.none<string>())),
        ),
    list: (at: string) => FileSystem.FileSystem.use((fs) => fs.readDirectory(at)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>()))),
    refuseStale: <E, R>({ artifact, rebuild, files, recorded, digest }: { readonly artifact: string; readonly rebuild: string; readonly files: readonly string[]; readonly recorded: Record.ReadonlyRecord<string, string>; readonly digest: (file: string) => Effect.Effect<string | null, E, R> }) =>
        Effect.filter(files, (file) => Effect.match(digest(file), { onFailure: Function.constTrue, onSuccess: (current) => current !== recorded[file] }), { concurrency: 'unbounded' }).pipe(
            Effect.flatMap(Array.match({ onEmpty: () => Effect.void, onNonEmpty: (changed) => Effect.fail(NxError.of({ _tag: 'Stale', changed, rebuild }, artifact)) })),
        ),
    freshOnDisk,
    cache: <A, Encoded>({ workspaceRoot, name, schema }: { readonly workspaceRoot: string; readonly name: string; readonly schema: Schema.Codec<A, Encoded> }) => {
        const envGeneration = getDaemonClientEnvGeneration();
        const cache = new PluginCache<{ readonly stamp: string; readonly encoded: Encoded }>(dataDirectory(workspaceRoot, `${name}.hash`));
        const find = (key: object, stamp: string) =>
            Option.fromUndefinedOr(cache.get(hashObject({ ...key, workspaceRoot }))).pipe(
                Option.filter((entry) => entry.stamp === stamp),
                Option.flatMap(({ encoded }) => Option.map(Schema.decodeUnknownOption(schema)(encoded), (decoded) => ({ encoded, decoded }))),
            );
        return {
            find,
            read: Effect.fnUntraced(function* <E, R>(key: object, stamp: string, compute: Effect.Effect<Encoded, E, R>) {
                const held = find(key, stamp);
                if (Option.isSome(held)) {
                    return held.value.decoded;
                }
                const encoded = yield* compute;
                const decoded = yield* Schema.decodeEffect(schema)(encoded);
                if (getDaemonClientEnvGeneration() === envGeneration) {
                    cache.set(hashObject({ ...key, workspaceRoot }), { stamp, encoded });
                    cache.writeToDisk();
                }
                return decoded;
            }),
        };
    },

    // --- [MANIFESTS]

    Dependencies,
    Platform: Schema.Literals(['darwin', 'linux', 'win32'] as const satisfies readonly NodeJS.Platform[]),
    readTsconfigEmit: (workspaceRoot: string, root: string, jsonCache: RawTsconfigJsonCache = new Map()): { readonly emitting: boolean; readonly sources: readonly string[]; readonly installed: readonly string[] } => {
        const base = normalizeRoot(root);
        const entry = posix.join(base, 'tsconfig.json');
        const packageDir = resolve(workspaceRoot, base);
        const entryAbs = resolve(packageDir, 'tsconfig.json');
        if (!existsSync(entryAbs)) {
            return { emitting: false, sources: [escapeGlob(entry)], installed: [] };
        }
        const load: (id: '@nx/js/internal') => { readonly walkTsconfigExtendsChain: typeof walkTsconfigExtendsChain } = createRequire(import.meta.url);
        const seen = new Set<string>();
        const sources: string[] = [];
        const installed: string[] = [];
        const record = (file: string) => {
            const rel = relativize(workspaceRoot, file);
            if (isWorkspacePath(rel)) {
                sources.push(escapeGlob(rel));
                return;
            }
            installed.push(file);
        };
        const visit = (configAbs: string): boolean => {
            if (seen.has(configAbs)) {
                return false;
            }
            seen.add(configAbs);
            record(configAbs);
            const chain: TsconfigJson[] = [];
            load('@nx/js/internal').walkTsconfigExtendsChain(
                configAbs,
                (at, rawJson) => {
                    record(at);
                    chain.push(Schema.decodeUnknownOption(TsconfigJson)(rawJson).pipe(Option.getOrElse(() => ({}))));
                    return 'continue';
                },
                { jsonCache },
            );
            const [own] = chain;
            const isSolution = own !== undefined && own.files?.length === 0 && own.include === undefined;
            const noEmit = Array.findFirst(chain, ({ compilerOptions }) => compilerOptions?.noEmit !== undefined).pipe(Option.flatMapNullishOr(({ compilerOptions }) => compilerOptions?.noEmit));
            const selfEmitting = !isSolution && !Option.contains(noEmit, true);
            const refsEmitting = (own?.references ?? [])
                .map(({ path }) => resolve(dirname(configAbs), extname(path) === '.json' ? path : join(path, 'tsconfig.json')))
                .filter((refAbs) => isContained(relative(packageDir, refAbs)))
                .map(visit)
                .some(Boolean);
            return selfEmitting || refsEmitting;
        };
        return { emitting: visit(entryAbs), sources: Array.dedupe(sources), installed: Array.dedupe(installed) };
    },

    // --- [INPUTS]

    configInputs: Effect.fnUntraced(function* ({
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
        const probes = folders.filter(isWorkspacePath).map((folder) =>
            Array.span(
                ancestorsOrSelf(folder).map((at) => posix.join(at, 'tsconfig.json')),
                (at) => !existsSync(join(workspaceRoot, at)),
            ),
        );
        const extended: string[] = [];
        Array.dedupe(probes.flatMap(([, present]) => Array.take(present, 1))).forEach((tsconfig) =>
            walkTsconfigExtendsChain(
                join(workspaceRoot, tsconfig),
                (at) => {
                    extended.push(relativize(workspaceRoot, at));
                    return 'continue';
                },
                { jsonCache },
            ),
        );
        const outside = (at: string) => isWorkspacePath(at) && posix.dirname(at) !== root;
        return {
            dependsOn: codegen === undefined ? [] : [codegen, `^${codegen}`],
            inputs: [
                `^${input}`,
                ...loaded.filter(outside).map((at) => fileset(at)),
                ...Array.difference(Array.dedupe(extended), Array.fromNullishOr(['tsconfig.base.json', 'tsconfig.json'].find((tsconfig) => existsSync(join(workspaceRoot, tsconfig)))))
                    .filter(outside)
                    .map((at) => ({ json: fileset(at), fields: ['compilerOptions'] })),
                ...(codegen === undefined ? [] : [{ dependentTasksOutputFiles: '**/*', transitive: true }]),
                { externalDependencies: [...packages] },
            ],
            tsconfigs: Array.dedupe([...probes.flatMap(([missing]) => missing), ...extended]).filter(isWorkspacePath),
        };
    }),
    imports: ({ workspaceRoot, file, specifiers = [] }: { readonly workspaceRoot: string; readonly file: string; readonly specifiers?: readonly string[] }) => {
        const at = join(workspaceRoot, file);
        const [found] = findImports({ [library.name]: [at] });
        return {
            static: walkPackages(
                workspaceRoot,
                [...specifiers, ...(found?.staticImportExpressions ?? [])].map((specifier) => [specifier, at]),
            ),
            dynamic: (found?.dynamicImportExpressions ?? []).flatMap((specifier) => {
                const closure = walkPackages(workspaceRoot, [[specifier, at]]);
                return Array.take(closure.workspace, 1).map(({ name }) => ({ name, ...closure }));
            }),
        };
    },
    findPackages: (input: { readonly workspaceRoot: string; readonly file: string; readonly specifiers: readonly string[]; readonly loaded: readonly string[]; readonly generated?: { readonly root: string; readonly names: readonly string[] } }) => {
        const compute = () => {
            const { workspaceRoot, file, specifiers, loaded, generated } = input;
            const scanned = Array.isReadonlyArrayEmpty(loaded) ? [] : findImports({ [library.name]: loaded.map((at) => join(workspaceRoot, at)) }).flatMap((imported) => [...imported.staticImportExpressions, ...imported.dynamicImportExpressions].map((specifier) => [specifier, imported.file] as const));
            const found = [...specifiers.map((specifier) => [specifier, join(workspaceRoot, file)] as const), ...scanned]
                .filter(([specifier, from]) => !specifier.startsWith('#') && !(generated !== undefined && isContained(relative(generated.root, from)) && generated.names.some((name) => specifier === name || specifier.startsWith(`${name}/`))))
                .flatMap(([specifier, from]) => Array.fromNullishOr(findManifest(specifier, from)));
            const installed = Array.dedupe(found).filter((at) => at.split(sep).includes('node_modules'));
            const [external, projects] = Array.partition(Array.dedupe(installed.map((at) => realpathSync(at))), (at) => {
                const { name } = readJsonFile<PackageJson>(at);
                return at.split(sep).includes('node_modules') ? Result.succeed(name) : Result.fail(name);
            });
            return { installed, packages: Array.dedupe(external), projects: Array.dedupe(projects) };
        };
        return freshOnDisk() ? compute() : packageResolutions.getOrInsertComputed(hashObject(input), compute);
    },
    joinInputs: (inputs: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => {
        const [external, kept] = Array.partition(inputs, (entry) => (Predicate.hasProperty(entry, 'externalDependencies') && Array.isArray(entry.externalDependencies) ? Result.succeed(entry.externalDependencies) : Result.fail(entry)));
        const deps = Array.dedupe(external.flat());
        return [...Array.dedupe(kept), ...(deps.length > 0 ? [{ externalDependencies: deps }] : [])];
    },
    platformInput: (namedInputs?: Readonly<Record<string, unknown>>): 'platform' | typeof PLATFORM_INPUT => (namedInputs !== undefined && 'platform' in namedInputs ? 'platform' : PLATFORM_INPUT),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NxWorkspace };
