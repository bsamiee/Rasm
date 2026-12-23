import { createRequire, findPackageJSON } from 'node:module';
import { basename, delimiter, dirname, isAbsolute, join, posix, relative, win32 } from 'node:path';
import process from 'node:process';
import { detectPackageManager, type ExecutorContext, escapeGlob, getPackageManagerCommand, normalizePath } from '@nx/devkit';
import { createTaskId, FileLock, getDaemonClientEnvGeneration, hashObject, type PackageJsonDependencySection, PluginCache } from '@nx/devkit/internal';
import detectIndent from 'detect-indent';
import { detectNewlineGraceful } from 'detect-newline';
import { Array, Effect, FileSystem, Function, flow, Option, Record, Result, Schema, type SchemaAST, SchemaTransformation, String, Struct, UndefinedOr } from 'effect';
import { applyEdits, type JSONPath, type ModificationOptions, modify } from 'jsonc-parser';
import { sharedDataDirectory, workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { NxError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const MACHINE_COMMAND = /\b(?:hostname|sw_vers|whoami)\b|\bid\s+-un\b|\buname\s+-n\b|\/(?:Users|opt\/homebrew)\//v;
const MACHINE_VARIABLES: ReadonlySet<string> = new Set([
    'HOME',
    'USER',
    'USERNAME',
    'USERPROFILE',
    'LOGNAME',
    'HOSTNAME',
    'TMPDIR',
    'TEMP',
    'TMP',
    'PWD',
    'OLDPWD',
    'SHELL',
    'PATH',
    'SSH_AUTH_SOCK',
    'SSH_TTY',
    'DISPLAY',
    'XDG_RUNTIME_DIR',
    'TERM_SESSION_ID',
    'ZELLIJ_SESSION_NAME',
    'SHLVL',
    'UID',
    'COMPUTERNAME',
    'APPDATA',
    'LOCALAPPDATA',
    'GITHUB_RUN_ID',
    'GITHUB_RUN_ATTEMPT',
    'RUNNER_TEMP',
]);
const PLATFORMS: Record.ReadonlyRecord<string, 'darwin' | 'linux' | 'win32'> = { darwin: 'darwin', macos: 'darwin', osx: 'darwin', maccatalyst: 'darwin', ios: 'darwin', tvos: 'darwin', linux: 'linux', windows: 'win32' };
const STORE_PATH = /^\/nix\/store\/[0-9a-df-np-sv-z]{32}-[^\/]+(?:\/|$)/v;

// --- [TYPES] ---------------------------------------------------------------------------

class WorkspaceDependencies extends Schema.Opaque<WorkspaceDependencies>()(
    Schema.Struct(Struct.Record(['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] as const satisfies readonly PackageJsonDependencySection[], Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))))),
) {
    static readonly names = (held: WorkspaceDependencies, collections: readonly PackageJsonDependencySection[] = Struct.keys(WorkspaceDependencies.fields)): readonly string[] => Array.dedupe(collections.flatMap((collection) => Record.keys(held[collection])));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePackageManifest = Schema.decodeUnknownResult(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.optionalKey(Schema.String) }));

const findManifest = (specifier: string, base?: string | URL) =>
    Option.fromUndefinedOr(UndefinedOr.liftThrowable(findPackageJSON)(specifier, base)).pipe(
        Option.filter((f) => basename(f) === 'package.json'),
        Option.getOrUndefined,
    );
const isContained = (rel: string): boolean => win32.parse(rel).root === '' && isContainedRelativePath(rel);
const normalizeRoot = (root: string): string => posix.normalize(normalizePath(root)).replace(/\/$/v, '') || '.';
const ancestors = (at: string): readonly string[] => Array.unfold(isAbsolute(at) ? at : normalizeRoot(at), (p) => Option.liftPredicate((isAbsolute(p) ? dirname : posix.dirname)(p), (parent) => parent !== p).pipe(Option.map((parent) => [parent, parent] as const)));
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

const NxWorkspace = {
    MANIFESTS: ['package.json', 'pnpm-workspace.yaml', 'lerna.json'] as const,
    library: readPackageManifest(import.meta.url),
    findManifest,
    isContained,
    isWorkspacePath: (rel: string): boolean => isContained(rel) && !normalizePath(rel).split('/').includes('node_modules'),
    isMachineVariable: (variable: string): boolean => MACHINE_VARIABLES.has(variable.toUpperCase()),
    isMachineCommand: (command: string): boolean => MACHINE_COMMAND.test(command),
    isStorePath: (path: string): boolean => STORE_PATH.test(path),
    sccacheBasedirs: (...directories: readonly string[]): Record.ReadonlyRecord<string, string> =>
        Option.fromUndefinedOr(process.env['SCCACHE_BASEDIRS']).pipe(Option.filter(String.isNonEmpty), Option.match({ onNone: () => ({}), onSome: (basedirs) => ({ SCCACHE_BASEDIRS: Array.dedupe([basedirs, ...directories]).join(delimiter) }) })),
    normalizeRoot,
    ancestors,
    relativize: (workspaceRoot: string, absolutePath: string): string => normalizePath(relative(workspaceRoot, absolutePath)) || '.',
    readPackageManifest,
    decode,
    dataDirectory: (workspaceRoot: string, ...segments: readonly string[]): string => join(workspaceDataDirectoryForWorkspace(workspaceRoot), ...segments),
    isolatedDirectories: (root: string) => ({ NX_WORKSPACE_DATA_DIRECTORY: join(root, 'workspace-data'), NX_CACHE_DIRECTORY: join(root, 'cache') }),
    restore: ({ root, taskGraph, projectName = '', targetName = '', configurationName }: Pick<ExecutorContext, 'root' | 'taskGraph' | 'projectName' | 'targetName' | 'configurationName'>) => {
        const prerequisites = taskGraph?.dependencies[createTaskId(projectName, targetName, configurationName)] ?? [];
        return (tree: string) =>
            Effect.gen(function* () {
                const { run } = yield* Effect.promise(() => import('@rasm/process/child/run'));
                const { exec, ciInstall } = getPackageManagerCommand(detectPackageManager(tree), tree);
                const env = { NX_CACHE_DIRECTORY: sharedDataDirectory(root, 'cache'), NX_WORKSPACE_DATA_DIRECTORY: sharedDataDirectory(root, 'workspace-data'), NX_PROJECT_GRAPH_CACHE_DIRECTORY: undefined, CACHE_DIR: join(tree, '.cache'), ARTIFACTS_DIR: join(tree, '.artifacts') };
                yield* run(String.split(ciInstall, ' '), { cwd: tree, env });
                yield* Effect.forEach(prerequisites, ({ id }) => run([...String.split(exec, ' '), 'nx', 'run', id], { cwd: tree, env, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
            });
    },
    ancestorsOrSelf: (at: string): readonly string[] => [at, ...ancestors(at)],
    fileset: (path: string, ...globs: readonly string[]): string => posix.join('{workspaceRoot}', escapeGlob(path), ...globs),
    projectAt: (root: string): string => `directory:${escapeGlob(root)}`,
    slug: (name: string): string => name.replace(/^@/v, '').replaceAll('/', '-'),
    Root: Schema.NonEmptyString.pipe(Schema.decodeTo(Schema.NonEmptyString, SchemaTransformation.transform({ decode: normalizeRoot, encode: Function.identity }))),
    Platform: Schema.Literals(['darwin', 'linux', 'win32'] as const satisfies readonly NodeJS.Platform[]),
    platform: (system: string) => Record.get(PLATFORMS, system.toLowerCase()),
    read: (at: string) =>
        FileSystem.FileSystem.use((fs) => fs.readFileString(at)).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Option.none<string>())),
        ),
    // Nx's lock of a file, held until the scope closes
    hold: Effect.fnUntraced(function* (path: string) {
        yield* FileSystem.FileSystem.use((fs) => fs.makeDirectory(dirname(path), { recursive: true }));
        const lock = new FileLock(path);
        yield* Effect.uninterruptibleMask((restore) =>
            Effect.sync(() => lock.tryLock()).pipe(
                Effect.tap((held) => (held ? Effect.void : restore(Effect.promise(() => lock.wait())))),
                Effect.repeat({ until: (held) => held }),
                Effect.andThen(Effect.addFinalizer(() => Effect.sync(() => lock.unlock()))),
            ),
        );
    }),
    list: (at: string) => FileSystem.FileSystem.use((fs) => fs.readDirectory(at)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>()))),
    decodeFile: <S extends Schema.Top>(schema: S, file: string, { root = '', ...decoding }: Parameters<typeof decode<S, string>>[2] & { readonly root?: string } = {}) => FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, file))).pipe(Effect.flatMap(decode<S, string>(schema, file, decoding))),
    decodeOptionalFile: <S extends Schema.Top>(schema: S, file: string, { root = '', ...decoding }: Parameters<typeof decode<S, string>>[2] & { readonly root?: string } = {}) => NxWorkspace.read(join(root, file)).pipe(Effect.flatMap(flow(Option.map(decode<S, string>(schema, file, decoding)), Effect.transposeOption))),
    editJson: (text: string, edits: readonly (readonly [path: Readonly<JSONPath>, value: unknown])[], options: Omit<ModificationOptions, 'formattingOptions'> = {}): string => {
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
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NxWorkspace, WorkspaceDependencies };
