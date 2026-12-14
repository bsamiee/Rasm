import { AsyncLocalStorage } from 'node:async_hooks';
import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { createRequire, findPackageJSON, isBuiltin } from 'node:module';
import { basename, dirname, extname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import { env } from 'node:process';
import { pathToFileURL } from 'node:url';
import { escapeGlob, normalizePath, readJsonFile, type TargetConfiguration } from '@nx/devkit';
import { getDaemonClientEnvGeneration, hashObject, type PackageJson, type PackageJsonDependencySection, PluginCache } from '@nx/devkit/internal';
import type { RawTsconfigJsonCache, walkTsconfigExtendsChain } from '@nx/js/internal';
import detectIndent from 'detect-indent';
import { detectNewlineGraceful } from 'detect-newline';
import { Array, Effect, FileSystem, Function, flow, Option, Predicate, Record, Result, Schema, type SchemaAST, SchemaTransformation, Struct, UndefinedOr } from 'effect';
import { applyEdits, type JSONPath, type ModificationOptions, modify } from 'jsonc-parser';
import { isOnDaemon } from 'nx/src/daemon/is-on-daemon';
import { findImports } from 'nx/src/native';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { NxError } from '#/errors';
import { Reach } from '#/reach';

// --- [TYPES] ---------------------------------------------------------------------------

type PackageClosure = { readonly workspace: readonly { readonly name: string; readonly root: string }[]; readonly packages: readonly string[]; readonly installed: readonly string[] };
type ImportResult = PackageClosure & { readonly files: readonly string[]; readonly dynamic: readonly (PackageClosure & { readonly name: string })[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATFORM_INPUT = { runtime: 'node -p process.platform+process.arch' } as const;
const DECLARATION_FILE = /\.d\.[cm]?ts$/u;
const TS_SOURCE = /\.[cm]?tsx?$/u;
const PLATFORMS: Record.ReadonlyRecord<string, 'darwin' | 'linux' | 'win32'> = { darwin: 'darwin', macos: 'darwin', maccatalyst: 'darwin', ios: 'darwin', tvos: 'darwin', linux: 'linux', windows: 'win32' };
const TYPE_ONLY_IMPORT = /^\s*(?:import|export)\s+(?:type\s+(?:[\s\S]*?from\s+)?|\{\s*(?:type\s+[^,}]+(?:\s*,\s*type\s+[^,}]+)*,?\s*)\}\s*from\s+)['"][^'"]+['"]\s*;?/gmu;

// --- [MODELS] --------------------------------------------------------------------------

const decodePackageManifest = Schema.decodeUnknownResult(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.optionalKey(Schema.String) }));
const decodeTsconfig = Schema.decodeUnknownOption(
    Schema.Struct({
        files: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
        include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        compilerOptions: Schema.optionalKey(Schema.Struct({ noEmit: Schema.Boolean.pipe(Schema.optionalKey) })),
        references: Schema.Struct({ path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
    }),
);
class Dependencies extends Schema.Opaque<Dependencies>()(
    Schema.Struct(Struct.Record(['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] as const satisfies readonly PackageJsonDependencySection[], Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))))),
) {
    static readonly names = (held: Dependencies, collections: readonly PackageJsonDependencySection[] = Struct.keys(Dependencies.fields)): readonly string[] => Array.dedupe(collections.flatMap((collection) => Record.keys(held[collection])));
}

// --- [SERVICES] ------------------------------------------------------------------------

const requestToken = new AsyncLocalStorage<object>();
const freshOnDisk = (): boolean => env['NX_DAEMON_PROCESS'] === 'true' || isOnDaemon() || env['VITEST'] === 'true';
const makeMemory = <T>(create: () => T): (() => T) => {
    const persistent = new Map<string, T>();
    const perRequest = new WeakMap<object, T>();
    return () => (freshOnDisk() ? UndefinedOr.match(requestToken.getStore(), { onUndefined: create, onDefined: (token) => perRequest.getOrInsertComputed(token, create) }) : persistent.getOrInsertComputed('value', create));
};
const importSession = makeMemory(() => ({
    scans: new Map<string, { readonly static: readonly string[]; readonly dynamic: readonly string[] }>(),
    targets: new Map<string, Map<string, Result.Result<string, string | undefined>>>(),
    manifests: new Map<string, Map<string, string | undefined>>(),
    realpaths: new Map<string, string>(),
    walks: new Map<string, ImportResult>(),
}));

// --- [OPERATIONS] ----------------------------------------------------------------------

const findManifest = (specifier: string, base?: string | URL) =>
    Option.fromUndefinedOr(UndefinedOr.liftThrowable(findPackageJSON)(specifier, base)).pipe(
        Option.filter((f) => basename(f) === 'package.json'),
        Option.getOrUndefined,
    );
const isContained = (rel: string): boolean => rel === '' || (!isAbsolute(rel) && !posix.isAbsolute(rel) && rel !== '..' && !rel.startsWith('../') && !rel.startsWith('..\\'));
const normalizeRoot = (root: string): string => posix.normalize(normalizePath(root)).replace(/\/$/u, '') || '.';
const ancestors = (at: string): readonly string[] => Array.unfold(isAbsolute(at) ? at : normalizeRoot(at), (p) => Option.liftPredicate((isAbsolute(p) ? dirname : posix.dirname)(p), (parent) => parent !== p).pipe(Option.map((parent) => [parent, parent] as const)));
const isWorkspacePath = (rel: string): boolean => isContained(rel) && !normalizePath(rel).split('/').includes('node_modules');
const relativize = (workspaceRoot: string, absolutePath: string): string => normalizePath(relative(workspaceRoot, absolutePath)) || '.';
const decode = <S extends Schema.Top, I = S['Encoded']>(schema: S, file: string, { parse = Result.succeed, options }: { readonly parse?: (input: I) => Result.Result<unknown, unknown>; readonly options?: SchemaAST.ParseOptions } = {}) => {
    const decodeValue = Schema.decodeUnknownEffect(schema);
    const undecodable = NxError.from({ _tag: 'Undecodable', files: [file] }, file);
    return (input: I): Effect.Effect<S['Type'], NxError, S['DecodingServices']> => Result.match(parse(input), { onFailure: (e) => Effect.fail(undecodable(e)), onSuccess: (parsed) => decodeValue(parsed, options).pipe(Effect.mapError(undecodable)) });
};
const readPackageManifest = (moduleUrl: string) =>
    Result.fromOption(Option.fromUndefinedOr(findManifest(moduleUrl)), () => NxError.of({ _tag: 'Missing', expected: 'package.json' }, moduleUrl)).pipe(
        Result.flatMap((m) => decodePackageManifest(createRequire(moduleUrl)(m))),
        Result.getOrThrow,
    );
const library = readPackageManifest(import.meta.url);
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
    MANIFESTS: ['package.json', 'pnpm-workspace.yaml', 'lerna.json'] as const,
    library,
    findManifest,
    isContained,
    isWorkspacePath,
    normalizeRoot,
    ancestors,
    relativize,
    readPackageManifest,
    decode,
    freshOnDisk,
    makeMemory,
    Dependencies,
    dataDirectory: (workspaceRoot: string, ...segments: readonly string[]): string => join(workspaceDataDirectoryForWorkspace(workspaceRoot), ...segments),
    isolatedDirectories: (root: string) => ({ NX_WORKSPACE_DATA_DIRECTORY: join(root, 'workspace-data'), NX_CACHE_DIRECTORY: join(root, 'cache') }),
    ancestorsOrSelf: (at: string): readonly string[] => [at, ...ancestors(at)],
    fileset: (path: string, ...globs: readonly string[]): string => posix.join('{workspaceRoot}', escapeGlob(path), ...globs),
    hasConfig: (folder: string, tool: string): boolean => ['ts', 'mts', 'cts', 'js', 'mjs', 'cjs'].some((ext) => existsSync(join(folder, `${tool}.config.${ext}`))),
    projectAt: (root: string): string => `directory:${escapeGlob(root)}`,
    slug: (name: string): string => name.replace(/^@/u, '').replaceAll('/', '-'),
    Root: Schema.NonEmptyString.pipe(Schema.decodeTo(Schema.NonEmptyString, SchemaTransformation.transform({ decode: normalizeRoot, encode: Function.identity }))),
    Platform: Schema.Literals(['darwin', 'linux', 'win32'] as const satisfies readonly NodeJS.Platform[]),
    platform: (system: string) => Record.get(PLATFORMS, system.toLowerCase()),
    withMemory: <A>(run: () => A): A => (freshOnDisk() ? requestToken.run({}, run) : run()),
    read: (at: string) =>
        FileSystem.FileSystem.use((fs) => fs.readFileString(at)).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Option.none<string>())),
        ),
    list: (at: string) => FileSystem.FileSystem.use((fs) => fs.readDirectory(at)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>()))),
    decodeFile: <S extends Schema.Top>(schema: S, file: string, { root = '', ...decoding }: Parameters<typeof decode<S, string>>[2] & { readonly root?: string } = {}) => FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, file))).pipe(Effect.flatMap(decode<S, string>(schema, file, decoding))),
    decodeOptionalFile: <S extends Schema.Top>(schema: S, file: string, { root = '', ...decoding }: Parameters<typeof decode<S, string>>[2] & { readonly root?: string } = {}) => NxWorkspace.read(join(root, file)).pipe(Effect.flatMap(flow(Option.map(decode<S, string>(schema, file, decoding)), Effect.transposeOption))),
    editJson: (text: string, edits: readonly (readonly [path: JSONPath, value: unknown])[], options: Omit<ModificationOptions, 'formattingOptions'> = {}): string => {
        const { type, amount } = detectIndent(text);
        const formattingOptions = { insertSpaces: type !== 'tab', tabSize: amount, eol: detectNewlineGraceful(text) };
        return Array.reduce(edits, text, (edited, [path, value]) => applyEdits(edited, modify(edited, [...path], value, { ...options, formattingOptions })));
    },
    cache: <A, Encoded>({ workspaceRoot, name, schema }: { readonly workspaceRoot: string; readonly name: string; readonly schema: Schema.Codec<A, Encoded> }) => {
        const envGen = getDaemonClientEnvGeneration();
        const cache = new PluginCache<{ readonly stamp: string; readonly encoded: Encoded }>(NxWorkspace.dataDirectory(workspaceRoot, `${name}.hash`));
        const optional = Schema.decodeUnknownOption(schema);
        const decodeCached = Schema.decodeEffect(schema);
        const find = (key: object, stamp: string) =>
            Option.fromUndefinedOr(cache.get(hashObject(key))).pipe(
                Option.filter((e) => e.stamp === stamp),
                Option.flatMap(({ encoded }) => Option.map(optional(encoded), (decoded) => ({ encoded, decoded }))),
            );
        return {
            find,
            read: <E, R>(key: object, stamp: string, compute: Effect.Effect<Encoded, E, R>): Effect.Effect<A, E | Schema.SchemaError, R> =>
                Option.match(find(key, stamp), {
                    onSome: ({ decoded }) => Effect.succeed(decoded),
                    onNone: Effect.fnUntraced(function* () {
                        const encoded = yield* compute;
                        const decoded = yield* decodeCached(encoded);
                        yield* getDaemonClientEnvGeneration() === envGen
                            ? Effect.sync(() => {
                                  cache.set(hashObject(key), { stamp, encoded });
                                  cache.writeToDisk();
                              })
                            : Effect.void;
                        return decoded;
                    }),
                }),
        };
    },
    readTsconfigEmit: (workspaceRoot: string, root: string, jsonCache: RawTsconfigJsonCache = new Map()): { readonly emitting: boolean; readonly sources: readonly string[]; readonly installed: readonly string[] } => {
        const packageDir = resolve(workspaceRoot, normalizeRoot(root));
        const config = join(packageDir, 'tsconfig.json');
        const chains = new Map<string, readonly (readonly [string, unknown])[]>();
        const visited = existsSync(config)
            ? Reach.from([config], (abs) =>
                  (Option.getOrUndefined(decodeTsconfig(chains.getOrInsertComputed(abs, () => extendsChain(abs, jsonCache))[0]?.[1]))?.references ?? []).map(({ path }) => resolve(dirname(abs), extname(path) === '.json' ? path : join(path, 'tsconfig.json'))).filter((ref) => isContained(relative(packageDir, ref))),
              )
            : [];
        const emitting = visited.some((abs) => {
            const decoded = (chains.get(abs) ?? []).map(([, raw]) => Option.getOrElse(decodeTsconfig(raw), () => ({ files: undefined, include: undefined, compilerOptions: undefined })));
            return (decoded[0]?.files?.length !== 0 || decoded[0].include !== undefined) && !Option.contains(Array.findFirst(decoded, ({ compilerOptions }) => compilerOptions?.noEmit !== undefined).pipe(Option.flatMapNullishOr(({ compilerOptions }) => compilerOptions?.noEmit)), true);
        });
        const [sources, installed] = Array.partition(existsSync(config) ? Array.dedupe([...visited, ...visited.flatMap((at) => (chains.get(at) ?? []).map(([f]) => f))]) : [config], (f) => Result.liftPredicate(relativize(workspaceRoot, f), isWorkspacePath, () => f));
        return { emitting, sources: sources.map(escapeGlob), installed };
    },
    configInputs: (spec: { readonly workspaceRoot: string; readonly root: string; readonly input: string; readonly loaded: readonly string[]; readonly packages: readonly string[]; readonly folders?: readonly string[]; readonly codegen?: string; readonly jsonCache?: RawTsconfigJsonCache }) => {
        const { workspaceRoot, root, input, loaded, packages, folders = [root], codegen, jsonCache = new Map() } = spec;
        const probes = folders.filter(isWorkspacePath).map((f) =>
            Array.span(
                NxWorkspace.ancestorsOrSelf(f).map((at) => posix.join(at, 'tsconfig.json')),
                (at) => !existsSync(join(workspaceRoot, at)),
            ),
        );
        const extended = Array.dedupe(probes.flatMap(([, present]) => Array.take(present, 1))).flatMap((ts) => extendsChain(join(workspaceRoot, ts), jsonCache).map(([at]) => relativize(workspaceRoot, at)));
        const outside = (at: string) => isWorkspacePath(at) && posix.dirname(at) !== root;
        const tsJson = Array.difference(Array.dedupe(extended), Array.fromNullishOr(['tsconfig.base.json', 'tsconfig.json'].find((f) => existsSync(join(workspaceRoot, f)))))
            .filter(outside)
            .map((at) => ({ json: NxWorkspace.fileset(at), fields: ['compilerOptions'] }));
        const inputs = [`^${input}`, ...loaded.filter(outside).map((at) => NxWorkspace.fileset(at)), ...tsJson, ...(codegen === undefined ? [] : [{ dependentTasksOutputFiles: '**/*', transitive: true }]), { externalDependencies: [...packages] }];
        return { dependsOn: codegen === undefined ? [] : [codegen, `^${codegen}`], inputs, tsconfigs: Array.dedupe([...probes.flatMap(([missing]) => missing), ...extended]).filter(isWorkspacePath) };
    },
    imports: (input: { readonly workspaceRoot: string; readonly file?: string; readonly files?: readonly string[]; readonly specifiers?: readonly string[]; readonly follow?: boolean | ((at: string) => boolean); readonly generated?: { readonly root: string; readonly names: readonly string[] } }): ImportResult => {
        const state = importSession();
        const manifestOf = (s: string, from: string) => state.manifests.getOrInsertComputed(from, () => new Map()).getOrInsertComputed(s, () => findManifest(s, from));
        const realpathOf = (at: string) => state.realpaths.getOrInsertComputed(at, () => UndefinedOr.liftThrowable((f: string) => realpathSync(f))(at) ?? at);
        const scan = (paths: readonly string[]) => {
            const uncached = paths.filter((at) => !DECLARATION_FILE.test(at) && !state.scans.has(at));
            const grouped = Array.isReadonlyArrayNonEmpty(uncached) ? Array.groupBy(findImports({ [library.name]: uncached }), Struct.get('file')) : {};
            uncached.forEach((at) => {
                const rows = grouped[at] ?? [];
                const rawStatic = rows.flatMap(Struct.get('staticImportExpressions')).filter((s) => !DECLARATION_FILE.test(s));
                const runtime = TS_SOURCE.test(at) && rawStatic.length > 0 ? (UndefinedOr.liftThrowable((p: string) => readFileSync(p, 'utf-8'))(at)?.replaceAll(TYPE_ONLY_IMPORT, '') ?? '') : undefined;
                state.scans.set(at, { static: runtime === undefined ? rawStatic : rawStatic.filter((s) => runtime.includes(s)), dynamic: rows.flatMap(Struct.get('dynamicImportExpressions')).filter((s) => !DECLARATION_FILE.test(s)) });
            });
            return paths.map((at) => [at, state.scans.get(at) ?? { static: Array.empty<string>(), dynamic: Array.empty<string>() }] as const);
        };
        return state.walks.getOrInsertComputed(hashObject({ ...input, follow: Predicate.isFunction(input.follow) ? 'custom' : input.follow }), () => {
            const { workspaceRoot, file, files = [], specifiers = [], follow = false, generated } = input;
            const entryFiles = Array.dedupe([...Array.fromNullishOr(file), ...files].map((at) => (isAbsolute(at) ? at : join(workspaceRoot, at))));
            const realRoot = realpathOf(workspaceRoot);
            const follows = Predicate.isFunction(follow) ? follow : (at: string) => isWorkspacePath(relativize(workspaceRoot, at)) || isWorkspacePath(relativize(realRoot, realpathOf(at)));
            const fallbackDirs = new Set<string>();
            const scannedFiles =
                follow === false
                    ? entryFiles
                    : Reach.from(entryFiles, (current) =>
                          scan([current]).flatMap(([from, found]) =>
                              [...found.static, ...found.dynamic].flatMap((s) =>
                                  isBuiltin(s) || (!/^(?:[.#/]|file:)/u.test(s) && !Option.exists(Option.fromUndefinedOr(manifestOf(s, from)), (m) => follows(m) || follows(realpathOf(m))))
                                      ? []
                                      : Result.match(
                                            state.targets.getOrInsertComputed(from, () => new Map()).getOrInsertComputed(s, () => Result.try({ try: () => createRequire(from).resolve(s), catch: () => manifestOf(s.startsWith('#') ? pathToFileURL(from).href : s, from) })),
                                            {
                                                onSuccess: (r) => (isAbsolute(r) && !DECLARATION_FILE.test(r) && follows(r) ? [r] : []),
                                                onFailure: (m) => {
                                                    Array.fromNullishOr(UndefinedOr.map(m, (p) => dirname(realpathOf(p))))
                                                        .filter(follows)
                                                        .forEach((d) => {
                                                            fallbackDirs.add(join(d, '**/*'));
                                                        });
                                                    return [];
                                                },
                                            },
                                        ),
                              ),
                          ),
                      );
            const resolvePkgs = (edges: readonly (readonly [string, string])[]): PackageClosure => {
                const manifests = Reach.from(
                    edges.filter(([s]) => !isBuiltin(s) && !/^[#.]/u.test(s)).flatMap(([s, from]) => Array.fromNullishOr(manifestOf(s, from))),
                    (at) => (isWorkspacePath(relativize(realRoot, realpathOf(at))) ? Record.keys(readJsonFile<PackageJson>(realpathOf(at)).dependencies ?? {}).flatMap((d) => Array.fromNullishOr(manifestOf(d, realpathOf(at)))) : []),
                );
                const [workspace, packages] = Array.partition(Array.dedupe(manifests.map(realpathOf)), (real) => {
                    const rel = relativize(realRoot, real);
                    const { name } = readJsonFile<PackageJson>(real);
                    return isWorkspacePath(rel) ? Result.succeed({ name, root: posix.dirname(rel) }) : Result.fail(real.split(sep).includes('node_modules') ? name : undefined);
                });
                return { workspace, packages: Array.dedupe(packages.filter(Predicate.isString)), installed: Array.dedupe(manifests.filter((at) => at.split(sep).includes('node_modules'))) };
            };
            const scanned = scan(scannedFiles);
            const allow = ([s, from]: readonly [string, string]) => generated === undefined || !isContained(relative(generated.root, from)) || !generated.names.some((n) => s === n || s.startsWith(`${n}/`));
            const seedFrom = UndefinedOr.match(file, { onUndefined: () => entryFiles[0] ?? join(workspaceRoot, 'package.json'), onDefined: (f) => (isAbsolute(f) ? f : join(workspaceRoot, f)) });
            const staticEdges = [...specifiers.map((s) => [s, seedFrom] as const), ...scanned.flatMap(([from, f]) => f.static.map((s) => [s, from] as const))].filter(allow);
            const dynamicEdges = scanned.flatMap(([from, f]) => f.dynamic.map((s) => [s, from] as const)).filter(allow);
            const dynamic = dynamicEdges.flatMap(([s, from]) => {
                const closure = resolvePkgs([[s, from]]);
                return Array.take(closure.workspace, 1).map(({ name }) => ({ name, ...closure }));
            });
            return { files: Array.dedupe([...scannedFiles, ...fallbackDirs]), ...resolvePkgs(follow === false ? staticEdges : [...staticEdges, ...dynamicEdges]), dynamic };
        });
    },
    joinInputs: (inputs: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => {
        const [external, kept] = Array.partition(inputs, (e) => (Predicate.hasProperty(e, 'externalDependencies') && Array.isArray(e.externalDependencies) ? Result.succeed(e.externalDependencies) : Result.fail(e)));
        return [...Array.dedupe(kept), ...(external.length > 0 ? [{ externalDependencies: Array.dedupe(external.flat()) }] : [])];
    },
    platformInput: (namedInputs?: Readonly<Record<string, unknown>>): 'platform' | typeof PLATFORM_INPUT => (namedInputs !== undefined && 'platform' in namedInputs ? 'platform' : PLATFORM_INPUT),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NxWorkspace };
