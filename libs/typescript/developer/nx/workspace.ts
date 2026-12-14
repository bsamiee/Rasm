import { AsyncLocalStorage } from 'node:async_hooks';
import { existsSync, realpathSync } from 'node:fs';
import { createRequire, findPackageJSON } from 'node:module';
import { basename, dirname, extname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import { env } from 'node:process';
import { escapeGlob, normalizePath, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { getDaemonClientEnvGeneration, hashObject, type PackageJson, PluginCache } from '@nx/devkit/internal';
import type { RawTsconfigJsonCache, walkTsconfigExtendsChain } from '@nx/js/internal';
import detectIndent from 'detect-indent';
import { detectNewlineGraceful } from 'detect-newline';
import { Array, Boolean, Combiner, Effect, FileSystem, Function, flow, Option, Predicate, Record, Result, Schema, type SchemaAST, SchemaTransformation, Struct, UndefinedOr } from 'effect';
import { applyEdits, type JSONPath, type ModificationOptions, modify } from 'jsonc-parser';
import { isOnDaemon } from 'nx/src/daemon/is-on-daemon';
import { findImports } from 'nx/src/native';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import type { PackageJsonDependencySection } from 'nx/src/utils/package-json';
import { NxError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

interface TsconfigVisit {
    readonly emitting: boolean;
    readonly files: readonly string[];
    readonly seen: ReadonlySet<string>;
}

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

const decodePackageManifest = Schema.decodeUnknownResult(PackageManifest);
const decodeTsconfig = Schema.decodeUnknownOption(TsconfigJson);

class Dependencies extends Schema.Opaque<Dependencies>()(
    Schema.Struct(Struct.Record(['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] as const satisfies readonly PackageJsonDependencySection[], Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))))),
) {
    static readonly names = (held: Dependencies, collections: readonly PackageJsonDependencySection[] = Struct.keys(Dependencies.fields)): readonly string[] => Array.dedupe(collections.flatMap((collection) => Record.keys(held[collection])));
}

// --- [SERVICES] ------------------------------------------------------------------------

const requestToken = new AsyncLocalStorage<object>();

const makeMemory = <K, V>(): (() => Map<K, V>) => {
    const persistent = new Map<K, V>();
    const perRequest = new WeakMap<object, Map<K, V>>();
    return () =>
        freshOnDisk()
            ? UndefinedOr.match(requestToken.getStore(), {
                  onUndefined: () => new Map<K, V>(),
                  onDefined: (token) =>
                      UndefinedOr.match(perRequest.get(token), {
                          onDefined: Function.identity,
                          onUndefined: () => {
                              const created = new Map<K, V>();
                              perRequest.set(token, created);
                              return created;
                          },
                      }),
              })
            : persistent;
};

const packageResolutions = makeMemory<string, { readonly installed: readonly string[]; readonly packages: readonly string[]; readonly projects: readonly string[] }>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const findManifest = flow(
    UndefinedOr.liftThrowable(findPackageJSON),
    Option.fromUndefinedOr,
    Option.filter((file) => basename(file) === 'package.json'),
    Option.getOrUndefined,
);

const isContained = (relativePath: string): boolean => relativePath === '' || (!isAbsolute(relativePath) && !posix.isAbsolute(relativePath) && relativePath !== '..' && !relativePath.startsWith('../') && !relativePath.startsWith('..\\'));

const normalizeRoot = (root: string): string => posix.normalize(normalizePath(root)).replace(/\/$/u, '') || '.';

const ancestors = (at: string): readonly string[] =>
    Array.unfold(isAbsolute(at) ? at : normalizeRoot(at), (path) => {
        const parent = (isAbsolute(path) ? dirname : posix.dirname)(path);
        return parent === path ? Option.none() : Option.some([parent, parent] as const);
    });

const ancestorsOrSelf = (at: string): readonly string[] => [at, ...ancestors(at)];

const isWorkspacePath = (relativePath: string): boolean => isContained(relativePath) && !normalizePath(relativePath).split('/').includes('node_modules');

const relativize = (workspaceRoot: string, absolutePath: string): string => normalizePath(relative(workspaceRoot, absolutePath)) || '.';

const fileset = (path: string, ...globs: readonly string[]): string => posix.join('{workspaceRoot}', escapeGlob(path), ...globs);

const rootTsconfig = (workspaceRoot: string): string | undefined => ['tsconfig.base.json', 'tsconfig.json'].find((tsconfig) => existsSync(join(workspaceRoot, tsconfig)));

const read = (at: string) =>
    FileSystem.FileSystem.use((fs) => fs.readFileString(at)).pipe(
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Option.none<string>())),
    );

const decode = <S extends Schema.Top, I = S['Encoded']>(schema: S, file: string, { parse = Result.succeed, options }: { readonly parse?: (input: I) => Result.Result<unknown, unknown>; readonly options?: SchemaAST.ParseOptions } = {}) => {
    const decodeValue = Schema.decodeUnknownEffect(schema);
    const undecodable = NxError.from({ _tag: 'Undecodable', files: [file] }, file);
    return (input: I): Effect.Effect<S['Type'], NxError, S['DecodingServices']> =>
        Result.match(parse(input), {
            onFailure: (error) => Effect.fail(undecodable(error)),
            onSuccess: (parsed) => decodeValue(parsed, options).pipe(Effect.mapError(undecodable)),
        });
};

const dataDirectory = (workspaceRoot: string, ...segments: readonly string[]): string => join(workspaceDataDirectoryForWorkspace(workspaceRoot), ...segments);

const readPackageManifest = (moduleUrl: string): PackageManifest =>
    Option.fromUndefinedOr(findManifest(moduleUrl)).pipe(
        Result.fromOption(() => NxError.of({ _tag: 'Missing', expected: 'package.json' }, moduleUrl)),
        Result.flatMap((manifest) => decodePackageManifest(createRequire(moduleUrl)(manifest))),
        Result.getOrThrow,
    );

const library = readPackageManifest(import.meta.url);

const freshOnDisk = (): boolean => env['NX_DAEMON_PROCESS'] === 'true' || isOnDaemon() || env['VITEST'] === 'true';

const visits = Struct.makeCombiner<TsconfigVisit>({ emitting: Boolean.ReducerOr, files: Array.getReadonlyReducerConcat(), seen: Combiner.last() });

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

const extendsChain = (at: string, jsonCache: RawTsconfigJsonCache): readonly (readonly [file: string, raw: unknown])[] => {
    const load: (id: '@nx/js/internal') => { readonly walkTsconfigExtendsChain: typeof walkTsconfigExtendsChain } = createRequire(import.meta.url);
    const chain = new Map<string, unknown>();
    load('@nx/js/internal').walkTsconfigExtendsChain(
        at,
        (file, raw) => {
            chain.set(file, raw);
            return 'continue';
        },
        { jsonCache },
    );
    return [...chain];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const NxWorkspace = {
    // --- [PATHS]

    MANIFESTS: ['package.json', 'pnpm-workspace.yaml', 'lerna.json'] as const,
    library,
    dataDirectory,
    isolatedDirectories: (root: string) => ({ NX_WORKSPACE_DATA_DIRECTORY: join(root, 'workspace-data'), NX_CACHE_DIRECTORY: join(root, 'cache') }),
    findManifest,
    isContained,
    isWorkspacePath,
    normalizeRoot,
    ancestors,
    ancestorsOrSelf,
    relativize,
    fileset,
    hasConfig: (folder: string, tool: string): boolean => ['ts', 'mts', 'cts', 'js', 'mjs', 'cjs'].some((extension) => existsSync(join(folder, `${tool}.config.${extension}`))),
    rootTsconfig,
    projectAt: (root: string): string => `directory:${escapeGlob(root)}`,
    slug: (name: string): string => name.replace(/^@/u, '').replaceAll('/', '-'),
    Root: Schema.NonEmptyString.pipe(Schema.decodeTo(Schema.NonEmptyString, SchemaTransformation.transform({ decode: normalizeRoot, encode: Function.identity }))),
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

    read,
    editJson: (text: string, edits: readonly (readonly [path: JSONPath, value: unknown])[], options: Omit<ModificationOptions, 'formattingOptions'> = {}): string => {
        const { type, amount } = detectIndent(text);
        const formattingOptions = { insertSpaces: type !== 'tab', tabSize: amount, eol: detectNewlineGraceful(text) };
        return Array.reduce(edits, text, (edited, [path, value]) => applyEdits(edited, modify(edited, [...path], value, { ...options, formattingOptions })));
    },
    decode,
    decodeFile: <S extends Schema.Top>(schema: S, file: string, { root = '', ...decoding }: Parameters<typeof decode<S, string>>[2] & { readonly root?: string } = {}) => FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, file))).pipe(Effect.flatMap(decode<S, string>(schema, file, decoding))),
    decodeOptionalFile: <S extends Schema.Top>(schema: S, file: string, { root = '', ...decoding }: Parameters<typeof decode<S, string>>[2] & { readonly root?: string } = {}) => read(join(root, file)).pipe(Effect.flatMap(flow(Option.map(decode<S, string>(schema, file, decoding)), Effect.transposeOption))),
    list: (at: string) => FileSystem.FileSystem.use((fs) => fs.readDirectory(at)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>()))),
    freshOnDisk,
    makeMemory,
    withMemory: <A>(run: () => A): A => (freshOnDisk() ? requestToken.run({}, run) : run()),
    cache: <A, Encoded>({ workspaceRoot, name, schema }: { readonly workspaceRoot: string; readonly name: string; readonly schema: Schema.Codec<A, Encoded> }) => {
        const envGeneration = getDaemonClientEnvGeneration();
        const cache = new PluginCache<{ readonly stamp: string; readonly encoded: Encoded }>(dataDirectory(workspaceRoot, `${name}.hash`));
        const optional = Schema.decodeUnknownOption(schema);
        const decodeCached = Schema.decodeEffect(schema);
        const find = (key: object, stamp: string) =>
            Option.fromUndefinedOr(cache.get(hashObject(key))).pipe(
                Option.filter((entry) => entry.stamp === stamp),
                Option.flatMap(({ encoded }) => Option.map(optional(encoded), (decoded) => ({ encoded, decoded }))),
            );
        return {
            find,
            read: <E, R>(key: object, stamp: string, compute: Effect.Effect<Encoded, E, R>): Effect.Effect<A, E | Schema.SchemaError, R> =>
                Option.match(find(key, stamp), {
                    onSome: ({ decoded }) => Effect.succeed(decoded),
                    onNone: () =>
                        compute.pipe(
                            Effect.flatMap((encoded) =>
                                decodeCached(encoded).pipe(
                                    Effect.tap(() =>
                                        Effect.when(
                                            Effect.sync(() => {
                                                cache.set(hashObject(key), { stamp, encoded });
                                                cache.writeToDisk();
                                            }),
                                            Effect.sync(() => getDaemonClientEnvGeneration() === envGeneration),
                                        ),
                                    ),
                                ),
                            ),
                        ),
                }),
        };
    },

    // --- [MANIFESTS]

    Dependencies,
    Platform: Schema.Literals(['darwin', 'linux', 'win32'] as const satisfies readonly NodeJS.Platform[]),
    readTsconfigEmit: (workspaceRoot: string, root: string, jsonCache: RawTsconfigJsonCache = new Map()): { readonly emitting: boolean; readonly sources: readonly string[]; readonly installed: readonly string[] } => {
        const packageDir = resolve(workspaceRoot, normalizeRoot(root));
        const config = join(packageDir, 'tsconfig.json');
        const visit = (configAbs: string, seen: ReadonlySet<string>): TsconfigVisit => {
            const chain = extendsChain(configAbs, jsonCache);
            const decoded = chain.map(([, raw]) => decodeTsconfig(raw).pipe(Option.getOrElse((): TsconfigJson => ({}))));
            const [own] = decoded;
            const noEmit = Array.findFirst(decoded, ({ compilerOptions }) => compilerOptions?.noEmit !== undefined).pipe(Option.flatMapNullishOr(({ compilerOptions }) => compilerOptions?.noEmit));
            const references = Array.reduce<string, TsconfigVisit>(
                (own?.references ?? []).map(({ path }) => resolve(dirname(configAbs), extname(path) === '.json' ? path : join(path, 'tsconfig.json'))).filter((refAbs) => isContained(relative(packageDir, refAbs))),
                { emitting: false, files: Array.empty<string>(), seen: seen.union(new Set([configAbs])) },
                (held, refAbs) => (held.seen.has(refAbs) ? held : visits.combine(held, visit(refAbs, held.seen))),
            );
            return { ...references, emitting: ((own?.files?.length !== 0 || own.include !== undefined) && !Option.contains(noEmit, true)) || references.emitting, files: [configAbs, ...chain.map(([at]) => at), ...references.files] };
        };
        const { emitting, files } = existsSync(config) ? visit(config, new Set()) : { emitting: false, files: [config] };
        const [sources, installed] = Array.partition(Array.dedupe(files), (file) => Result.liftPredicate(relativize(workspaceRoot, file), isWorkspacePath, () => file));
        return { emitting, sources: sources.map((at) => escapeGlob(at)), installed };
    },

    // --- [INPUTS]

    configInputs: ({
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
    }) => {
        const probes = folders.filter(isWorkspacePath).map((folder) =>
            Array.span(
                ancestorsOrSelf(folder).map((at) => posix.join(at, 'tsconfig.json')),
                (at) => !existsSync(join(workspaceRoot, at)),
            ),
        );
        const extended = Array.dedupe(probes.flatMap(([, present]) => Array.take(present, 1))).flatMap((tsconfig) => extendsChain(join(workspaceRoot, tsconfig), jsonCache).map(([at]) => relativize(workspaceRoot, at)));
        const outside = (at: string) => isWorkspacePath(at) && posix.dirname(at) !== root;
        return {
            dependsOn: codegen === undefined ? [] : [codegen, `^${codegen}`],
            inputs: [
                `^${input}`,
                ...loaded.filter(outside).map((at) => fileset(at)),
                ...Array.difference(Array.dedupe(extended), Array.fromNullishOr(rootTsconfig(workspaceRoot)))
                    .filter(outside)
                    .map((at) => ({ json: fileset(at), fields: ['compilerOptions'] })),
                ...(codegen === undefined ? [] : [{ dependentTasksOutputFiles: '**/*', transitive: true }]),
                { externalDependencies: [...packages] },
            ],
            tsconfigs: Array.dedupe([...probes.flatMap(([missing]) => missing), ...extended]).filter(isWorkspacePath),
        };
    },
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
    findPackages: (input: { readonly workspaceRoot: string; readonly file: string; readonly specifiers: readonly string[]; readonly loaded: readonly string[]; readonly generated?: { readonly root: string; readonly names: readonly string[] } }) =>
        packageResolutions().getOrInsertComputed(hashObject(input), () => {
            const { workspaceRoot, file, specifiers, loaded, generated } = input;
            const scanned = Array.isReadonlyArrayEmpty(loaded) ? [] : findImports({ [library.name]: loaded.map((at) => join(workspaceRoot, at)) }).flatMap((imported) => [...imported.staticImportExpressions, ...imported.dynamicImportExpressions].map((specifier) => [specifier, imported.file] as const));
            const found = [...specifiers.map((specifier) => [specifier, join(workspaceRoot, file)] as const), ...scanned]
                .filter(([specifier, from]) => !specifier.startsWith('#') && (generated === undefined || !isContained(relative(generated.root, from)) || !generated.names.some((name) => specifier === name || specifier.startsWith(`${name}/`))))
                .flatMap(([specifier, from]) => Array.fromNullishOr(findManifest(specifier, from)));
            const installed = Array.dedupe(found).filter((at) => at.split(sep).includes('node_modules'));
            const [external, projects] = Array.partition(Array.dedupe(installed.map((at) => realpathSync(at))), (at) => {
                const { name } = readJsonFile<PackageJson>(at);
                return at.split(sep).includes('node_modules') ? Result.succeed(name) : Result.fail(name);
            });
            return { installed, packages: Array.dedupe(external), projects: Array.dedupe(projects) };
        }),
    joinInputs: (inputs: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => {
        const [external, kept] = Array.partition(inputs, (entry) => (Predicate.hasProperty(entry, 'externalDependencies') && Array.isArray(entry.externalDependencies) ? Result.succeed(entry.externalDependencies) : Result.fail(entry)));
        return [...Array.dedupe(kept), ...(external.length > 0 ? [{ externalDependencies: Array.dedupe(external.flat()) }] : [])];
    },
    platformInput: (namedInputs?: Readonly<Record<string, unknown>>): 'platform' | typeof PLATFORM_INPUT => (namedInputs !== undefined && 'platform' in namedInputs ? 'platform' : PLATFORM_INPUT),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NxWorkspace };
