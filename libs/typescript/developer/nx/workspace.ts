import { readFileSync } from 'node:fs';
import { createRequire, findPackageJSON } from 'node:module';
import { availableParallelism, homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, posix, relative, resolve, win32 } from 'node:path';
import process, { platform } from 'node:process';
import { escapeGlob, type NxJsonConfiguration, normalizePath, workspaceRoot } from '@nx/devkit';
import type { PackageJsonDependencySection } from '@nx/devkit/internal';
import detectIndent from 'detect-indent';
import { Array, Context, Effect, FileSystem, Function, flow, Number, Option, Record, Result, Schema, type SchemaAST, SchemaTransformation, Struct, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import { applyEdits, type JSONPath, type ModificationOptions, modify } from 'jsonc-parser';
import { readParallelFromArgsAndEnv } from 'nx/src/command-line/yargs-utils/shared-options';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { NxError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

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
const CGROUP_V2_PATH = /^0::(?<path>\/.*)$/mv;
const CGROUP_QUOTA = /^(?<quota>\d+)\s+(?<period>\d+)/v;
const PERCENT = /^(?<value>\d+(?:\.\d+)?)%$/v;
const PLATFORMS = { darwin: /(?<!\p{L})(?:apple|darwin|ios|mac(?:catalyst|osx?)?|osx|tvos)(?!\p{L})/iv, linux: /(?<!\p{L})(?:many|musl)?linux/iv, win32: /(?<!\p{L})win(?:dows)?(?!\p{L})/iv } as const;
const STORE_PATH = /^\/nix\/store\/[0-9a-df-np-sv-z]{32}-[^\/]+(?:\/|$)/v;

// --- [TYPES] ---------------------------------------------------------------------------

const dependencyFields = Struct.Record(['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] as const satisfies readonly PackageJsonDependencySection[], Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))));
const Platform = Schema.Literals(Struct.keys(PLATFORMS) satisfies readonly NodeJS.Platform[]);
const Platforms = Schema.Array(Platform).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Placement = Schema.Struct({ platforms: Platforms, local: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))), configurations: Schema.Record(Schema.String, Schema.Struct({ platforms: Platforms })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) });
const UNPLACED = Schema.decodeSync(Placement)({});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePackageManifest = Schema.decodeUnknownResult(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.optionalKey(Schema.String) }));
const decodePlatform = Schema.decodeUnknownOption(Platform);
const decodePlacement = Schema.decodeUnknownOption(Placement);
const decodeSettings = Schema.decodeUnknownSync(Schema.Struct({ cacheDirectory: Schema.optionalKey(Schema.NonEmptyString) }));
const calling = () => Option.all({ system: decodePlatform(process.env['CALLER_PLATFORM'] ?? platform), remote: Option.some(Array.getSomes((process.env['REMOTE_PLATFORMS'] ?? '').split(' ').map((name) => decodePlatform(name)))), commands: Option.fromUndefinedOr(process.env['NAVGAN_HAND_BACK']) });

Reflect.deleteProperty(process.env, 'NAVGAN_ROUTE');

const findManifest = (specifier: string, base?: string | URL) =>
    Option.fromUndefinedOr(UndefinedOr.liftThrowable(findPackageJSON)(specifier, base)).pipe(
        Option.filter((f) => basename(f) === 'package.json'),
        Option.getOrUndefined,
    );
const findName =
    <Name extends string>(spellings: Record.ReadonlyRecord<Name, RegExp>) =>
    (text: string): Option.Option<Name> =>
        Option.map(
            Record.findFirst(spellings, (spelling) => spelling.test(text)),
            ([name]) => name,
        );
const isContained = (rel: string): boolean => win32.parse(rel).root === '' && isContainedRelativePath(rel);
const normalizeRoot = (root: string): string => posix.normalize(normalizePath(root)).replace(/\/$/v, '') || '.';
const ancestors = (path: string): readonly string[] => Array.unfold(isAbsolute(path) ? path : normalizeRoot(path), (p) => Option.liftPredicate((isAbsolute(p) ? dirname : posix.dirname)(p), (parent) => parent !== p).pipe(Option.map((parent) => [parent, parent] as const)));
const decode = <S extends Schema.Top, I = S['Encoded']>(schema: S, file: string, { parse = Result.succeed, options }: { readonly parse?: (input: I) => Result.Result<unknown, unknown>; readonly options?: SchemaAST.ParseOptions } = {}) => {
    const decodeValue = Schema.decodeUnknownEffect(schema);
    return (input: I): Effect.Effect<S['Type'], NxError, S['DecodingServices']> => Result.match(parse(input), { onFailure: (e) => Effect.fail(NxError.undecodable(file)(e)), onSuccess: (parsed) => decodeValue(parsed, options).pipe(Effect.mapError(NxError.undecodable(file))) });
};
const readPackageManifest = (moduleUrl: string) =>
    Result.fromOption(Option.fromUndefinedOr(findManifest(moduleUrl)), () => NxError.of({ _tag: 'Missing', expected: 'package.json' }, moduleUrl)).pipe(
        Result.flatMap((m) => decodePackageManifest(createRequire(moduleUrl)(m))),
        Result.getOrThrow,
    );

const readText = UndefinedOr.liftThrowable((path: string) => readFileSync(path, 'utf-8'));

const availableCpus = (): number => {
    const host = availableParallelism();
    return platform === 'linux'
        ? Option.fromUndefinedOr(readText('/proc/self/cgroup')).pipe(
              Option.flatMap((text) => Option.fromNullishOr(CGROUP_V2_PATH.exec(text)?.groups?.['path'])),
              Option.getOrElse(() => '/'),
              (cgroup) =>
                  Array.getSomes(
                      [cgroup, ...ancestors(cgroup)].map((folder) =>
                          Option.fromUndefinedOr(readText(join('/sys/fs/cgroup', folder, 'cpu.max'))).pipe(
                              Option.flatMap((text) => Option.fromNullishOr(CGROUP_QUOTA.exec(text.trim())?.groups)),
                              Option.map(({ quota, period }) => ({ quota: globalThis.Number(quota), period: globalThis.Number(period) })),
                              Option.filter(({ quota, period }) => quota > 0 && period > 0),
                              Option.map(({ quota, period }) => Number.clamp(Math.floor(quota / period), { minimum: 1, maximum: host })),
                          ),
                      ),
                  ),
              (quotas) => Array.min([host, ...quotas], Number.Order),
          )
        : host;
};

const NxWorkspace = {
    Current: Context.Reference('nx/workspace/Current', { defaultValue: () => workspaceRoot }),
    MANIFESTS: ['package.json', 'pnpm-workspace.yaml', 'lerna.json'] as const,
    ownManifest: readPackageManifest(import.meta.url),
    listOf: <S extends Schema.Constraint>(item: S) => Schema.Array(item).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    dependencyFields,
    dependencyNames: (manifest: Schema.Struct.Type<typeof dependencyFields>, sections: readonly PackageJsonDependencySection[] = Struct.keys(dependencyFields)): readonly string[] => Array.dedupe(sections.flatMap((section) => Record.keys(manifest[section]))),
    findManifest,
    isContained,
    isWorkspacePath: (rel: string): boolean => isContained(rel) && !normalizePath(rel).split('/').includes('node_modules'),
    isMachineVariable: (variable: string): boolean => MACHINE_VARIABLES.has(variable.toUpperCase()),
    isStorePath: (path: string): boolean => STORE_PATH.test(path),
    normalizeRoot,
    ancestors,
    relativize: (root: string, absolutePath: string): string => normalizePath(relative(root, absolutePath)) || '.',
    readPackageManifest,
    decode,
    dataDirectory: (root: string, ...segments: readonly string[]): string => join(workspaceDataDirectoryForWorkspace(root), ...segments),
    isolatedDirectories: (root: string) => ({ NX_WORKSPACE_DATA_DIRECTORY: join(root, 'workspace-data'), NX_CACHE_DIRECTORY: join(root, 'cache') }),
    ancestorsOrSelf: (path: string): readonly string[] => [path, ...ancestors(path)],
    fileset: (path: string, ...globs: readonly string[]): string => posix.join('{workspaceRoot}', escapeGlob(path), ...globs),
    outermostFilesets: (paths: Iterable<string>): string[] => {
        const unique = new Set(paths);
        return unique
            .values()
            .filter((path) => !ancestors(path).some((parent) => unique.has(parent)))
            .map((path) => NxWorkspace.fileset(path))
            .toArray();
    },
    exclusion: (root: string, glob: string): string => {
        const relativeGlob = posix.relative(escapeGlob(root), glob);
        return `!${isContained(relativeGlob) ? posix.join('{projectRoot}', relativeGlob) : posix.join('{workspaceRoot}', glob)}`;
    },
    filesIn: (folder: string): readonly [files: string, markdown: string] => [NxWorkspace.fileset(folder, '**/*'), `!${NxWorkspace.fileset(folder, '**/*.md')}`],
    cacheRoot: (root: string, { pluginsConfig }: Pick<NxJsonConfiguration, 'pluginsConfig'>): string => NxWorkspace.relativize(root, resolve(root, decodeSettings(pluginsConfig?.[NxWorkspace.ownManifest.name] ?? {}).cacheDirectory ?? process.env['CACHE_DIR'] ?? '.cache')),
    availableCpus,
    parallel: (capacity = availableCpus): number =>
        Option.fromUndefinedOr(process.env['NX_PARALLEL']).pipe(
            Option.flatMap((raw) => Option.fromNullishOr(PERCENT.exec(raw.trim())?.groups?.['value'])),
            Option.map((value) => Number.max(1, Math.floor((capacity() * globalThis.Number(value)) / 100))),
            Option.getOrElse(() => readParallelFromArgsAndEnv({}) ?? capacity()),
        ),
    projectSelector: (root: string): string => `directory:${escapeGlob(root)}`,
    slug: (name: string): string => name.replace(/^@/v, '').replaceAll('/', '-'),
    Root: Schema.NonEmptyString.pipe(Schema.decodeTo(Schema.NonEmptyString, SchemaTransformation.transform({ decode: normalizeRoot, encode: Function.identity }))),
    Platform,
    platform: findName(PLATFORMS),
    architecture: findName({ arm64: /a(?:arch|rm)64/iv, x64: /(?:amd|x|x86[\-_])64/iv }),
    system: (text: string): Option.Option<string> => Option.zipWith(NxWorkspace.architecture(text), NxWorkspace.platform(text), (processor, host) => `${{ arm64: 'aarch64', x64: 'x86_64' }[processor]}-${{ darwin: 'darwin', linux: 'linux', win32: 'windows' }[host]}`),
    platforms: (os: readonly string[]) => NxWorkspace.Platform.literals.filter((system) => !os.includes(`!${system}`) && (os.includes(system) || os.every((entry) => entry.startsWith('!')))),
    caller: (root: string) =>
        Option.map(calling(), ({ system, remote, commands }) => {
            const handBack = (line: string) => FileSystem.FileSystem.use((fs) => fs.writeFileString(commands, `${line} || exit; `, { flag: 'a' }));
            const words = (argv: readonly string[]) =>
                Result.map(
                    Result.all(
                        argv.map((each) =>
                            Option.match(
                                Array.findFirst(
                                    isAbsolute(each)
                                        ? ([
                                              ['"$top"', relative(root, each)],
                                              ['"$HOME"', relative(homedir(), each)],
                                          ] as const)
                                        : [],
                                    ([, relativePath]) => isContained(relativePath),
                                ),
                                { onNone: () => CommandLine.quote(each), onSome: ([base, relativePath]) => Result.map(CommandLine.quote(relativePath), (rest) => `${base}/${rest}`) },
                            ),
                        ),
                    ),
                    Array.join(' '),
                );
            const fetched = (file: string, destination: string) => Result.map(Result.all([words(['mkdir', '-p', dirname(destination)]), words(['navgan', 'fetch', relative(root, file), destination])]), Array.join(' && '));
            const hand = (steps: readonly ReturnType<typeof words>[]) =>
                Result.all(steps).pipe(
                    Effect.fromResult,
                    Effect.flatMap((lines) => handBack(`(cd "$(git rev-parse --show-toplevel)" && top=$PWD && ${lines.join(' && ')})`)),
                );
            return {
                platform: system,
                remote,
                handBack,
                fetch: (file: string, destination: string) => hand([fetched(file, destination)]),
                run: Effect.fnUntraced(function* ({ command, cwd = '.', env = {}, when }: { readonly command: Array.NonEmptyReadonlyArray<string>; readonly cwd?: string; readonly env?: Record.ReadonlyRecord<string, string>; readonly when?: Array.NonEmptyReadonlyArray<string> | undefined }) {
                    const fs = yield* FileSystem.FileSystem;
                    const files = yield* Effect.filter(Array.dedupe(command.filter((word) => isAbsolute(word) && isContained(relative(root, word)))), (path) => fs.exists(path));
                    const environment = ['env', ...Record.collect(env, (name, value) => `${name}=${value}`)];
                    yield* hand([
                        ...files.map((path) => Result.map(Result.all([words(['git', 'check-ignore', '-q', '--', path]), words(['rm', '-rf', '--', path]), fetched(path, path)]), ([ignored, emptied, fetchCommand]) => `{ ! ${ignored} || { ${emptied} && ${fetchCommand}; }; }`)),
                        words(['cd', resolve(root, cwd)]),
                        ...Array.fromNullishOr(when).map((probe) => Result.map(words([...environment, ...probe]), (test) => `{ ${test} >/dev/null 2>&1 || exit 0; }`)),
                        words([...environment, ...command]),
                    ]);
                }),
            };
        }),
    callerOnPlatform: (root: string) => Option.filter(NxWorkspace.caller(root), (caller) => caller.platform === platform),
    placement: (metadata: unknown, configuration?: string) => {
        const { platforms, local, configurations } = Option.getOrElse(decodePlacement(metadata), () => UNPLACED);
        const called = Option.toArray(calling());
        const caller = called.map(Struct.get('system'));
        const selected = Option.fromUndefinedOr(configuration).pipe(
            Option.flatMap((name) => Record.get(configurations, name)),
            Option.map(Struct.get('platforms')),
            Option.getOrElse(() => platforms),
        );
        const supported = Array.match(selected, { onEmpty: () => Platform.literals, onNonEmpty: Function.identity });
        const eligible = local && caller.length > 0 ? Array.intersection(supported, caller) : supported;
        const runner = Record.findFirst({ own: [platform], caller, remote: called.flatMap(Struct.get('remote')) }, (systems) => systems.some((system) => eligible.some((candidate) => candidate === system)));
        return { local, platforms: eligible, runsOn: Option.match(runner, { onNone: () => 'none' as const, onSome: ([machine]) => machine }) };
    },
    readOptional: (path: string) =>
        FileSystem.FileSystem.use((fs) => fs.readFileString(path)).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Option.none<string>())),
        ),
    listOptional: (path: string) => FileSystem.FileSystem.use((fs) => fs.readDirectory(path)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>()))),
    decodeFile: <S extends Schema.Top>(schema: S, file: string, { root = '', ...decoding }: Parameters<typeof decode<S, string>>[2] & { readonly root?: string } = {}) => FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, file))).pipe(Effect.flatMap(decode<S, string>(schema, file, decoding))),
    decodeOptionalFile: <S extends Schema.Top>(schema: S, file: string, { root = '', ...decoding }: Parameters<typeof decode<S, string>>[2] & { readonly root?: string } = {}) =>
        NxWorkspace.readOptional(join(root, file)).pipe(Effect.flatMap(flow(Option.map(decode<S, string>(schema, file, decoding)), Effect.transposeOption))),
    editJson: (text: string, edits: readonly (readonly [path: Readonly<JSONPath>, value: unknown])[], options: Omit<ModificationOptions, 'formattingOptions'> = {}): string => {
        const { type, amount } = detectIndent(text);
        const formattingOptions = { insertSpaces: type !== 'tab', tabSize: amount };
        return Array.reduce(edits, text, (edited, [path, value]) => applyEdits(edited, modify(edited, [...path], value, { ...options, formattingOptions })));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NxWorkspace };
