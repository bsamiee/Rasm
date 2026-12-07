import { hash } from 'node:crypto';
import { homedir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { platform } from 'node:process';
import { paths } from '@rasm/nx/paths';
import { Array, Cause, Config, Effect, FileSystem, Match, Option, type PlatformError, Record, Result, Schema } from 'effect';
import { Ini } from 'effect/encoding';
import { UserDirectories } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

type UnrealPlatform = 'darwin' | 'linux';

interface CompilerIdentity {
    readonly text: string;
    readonly stampFiles: readonly string[];
}

interface HostRegistry {
    readonly hostPlatform: UnrealPlatform;
    readonly hostName: 'Mac' | 'Linux';
    readonly settings: string;
    readonly installations: Record.ReadonlyRecord<string, string>;
    readonly stampFiles: readonly string[];
}

interface engine {
    readonly found: true;
    readonly project: string;
    readonly association: string;
    readonly root: string;
    readonly version: string;
    readonly identity: string;
    readonly digest: string;
    readonly platform: 'Mac' | 'Linux';
    readonly saved: string;
    readonly binaries: string;
    readonly scripts: string;
    readonly stampFiles: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATFORMS: readonly UnrealPlatform[] = ['darwin', 'linux'];
const HOST_NAMES: Record.ReadonlyRecord<UnrealPlatform, 'Mac' | 'Linux'> = { darwin: 'Mac', linux: 'Linux' };
const XCODE_SELECT_LINK = '/var/db/xcode_select_link';
const DEFAULT_XCODE_PLIST = '/Applications/Xcode.app/Contents/version.plist';
const ENVIRONMENT_VARIABLES = ['DEVELOPER_DIR', 'LINUX_MULTIARCH_ROOT', 'XDG_CONFIG_HOME'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Project = Schema.fromJsonString(Schema.Struct({ EngineAssociation: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed(''))) }));
const Launcher = Schema.fromJsonString(Schema.Struct({ InstallationList: Schema.Array(Schema.Struct({ AppName: Schema.String, InstallLocation: Schema.String })) }));
const Registry = Schema.Struct({ Installations: Schema.Record(Schema.String, Schema.String) });
const BuildVersion = Schema.fromJsonString(Schema.Struct({ MajorVersion: Schema.Int, MinorVersion: Schema.Int }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const versionFile = (at: string) => join(at, 'Engine', 'Build', 'Build.version');

const readOptionalString = (file: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(file).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(''))));

const readDarwinCompilerIdentity = Effect.fnUntraced(function* () {
    const fs = yield* FileSystem.FileSystem;
    const developerDir = yield* Config.option(Config.NonEmptyString('DEVELOPER_DIR'));
    const stampFiles = yield* Option.match(developerDir, {
        onSome: (dir) => Effect.succeed([resolve(dir, '..', 'version.plist')]),
        onNone: () =>
            fs.readLink(XCODE_SELECT_LINK).pipe(
                Effect.map((target) => [XCODE_SELECT_LINK, resolve(dirname(XCODE_SELECT_LINK), target, '..', 'version.plist')]),
                Effect.orElseSucceed(() => [XCODE_SELECT_LINK, DEFAULT_XCODE_PLIST]),
            ),
    });
    return { text: yield* readOptionalString(stampFiles.at(-1) ?? DEFAULT_XCODE_PLIST), stampFiles } satisfies CompilerIdentity;
});

const readLinuxCompilerIdentity = Effect.fnUntraced(function* (engineRoot: string) {
    const multiarch = yield* Config.option(Config.NonEmptyString('LINUX_MULTIARCH_ROOT'));
    const file = Option.match(multiarch, { onSome: (dir) => join(dir, 'ToolchainVersion.txt'), onNone: () => join(engineRoot, 'Engine', 'Config', 'Linux', 'Linux_SDK.json') });
    const text = yield* readOptionalString(file);
    return {
        text:
            text ||
            multiarch.pipe(
                Option.map(basename),
                Option.getOrElse(() => ''),
            ),
        stampFiles: [file],
    } satisfies CompilerIdentity;
});

const loadHostRegistry = (): Effect.Effect<Option.Option<HostRegistry>, never, FileSystem.FileSystem> => {
    const hostPlatform: UnrealPlatform | undefined = platform === 'darwin' || platform === 'linux' ? platform : undefined;
    return hostPlatform === undefined
        ? Effect.succeedNone
        : Effect.gen(function* () {
              const fs = yield* FileSystem.FileSystem;
              const settings =
                  hostPlatform === 'darwin'
                      ? join(homedir(), 'Library', 'Application Support', 'Epic')
                      : yield* UserDirectories.make({ platform: hostPlatform })
                            .config('Epic')
                            .pipe(Effect.orElseSucceed(() => join(homedir(), '.config', 'Epic')));
              const installIni = join(settings, 'UnrealEngine', 'Install.ini');
              const launcherDat = join(settings, 'UnrealEngineLauncher', 'LauncherInstalled.dat');
              const [{ Installations }, { InstallationList }] = yield* Effect.all(
                  [
                      fs.readFileString(installIni).pipe(
                          Effect.flatMap((text) => Effect.try({ try: () => Ini.parse(text), catch: (cause) => new Cause.UnknownError(cause, 'failed to parse INI') })),
                          Effect.flatMap(Schema.decodeUnknownEffect(Registry)),
                          Effect.orElseSucceed(() => ({ Installations: {} })),
                      ),
                      fs.readFileString(launcherDat).pipe(
                          Effect.flatMap(Schema.decodeEffect(Launcher)),
                          Effect.orElseSucceed(() => ({ InstallationList: [] })),
                      ),
                  ],
                  { concurrency: 'unbounded' },
              );
              return Option.some({
                  hostPlatform,
                  hostName: HOST_NAMES[hostPlatform],
                  settings,
                  installations: { ...Record.fromIterableWith(InstallationList, ({ AppName, InstallLocation }) => [AppName, InstallLocation] as const), ...Installations },
                  stampFiles: [installIni, launcherDat],
              });
          });
};

const resolveLocation = (descriptor: string, association: string, registry: HostRegistry): Effect.Effect<{ readonly folder: Option.Option<string>; readonly candidateStamps: readonly string[] }, PlatformError.PlatformError, FileSystem.FileSystem> =>
    Match.value(association).pipe(
        Match.when('', () =>
            Effect.gen(function* () {
                const fs = yield* FileSystem.FileSystem;
                const ancestors = paths.dirChain(dirname(descriptor));
                return { folder: yield* Effect.findFirst(ancestors, (at) => fs.exists(versionFile(at))), candidateStamps: ancestors.map(versionFile) };
            }),
        ),
        Match.when(
            (value) => /[/\\]/u.test(value),
            (value) => {
                const location = resolve(dirname(descriptor), value);
                return Effect.succeed({ folder: Option.some(location), candidateStamps: [versionFile(location)] });
            },
        ),
        Match.orElse((value) => {
            const location = registry.installations[value] ?? registry.installations[`UE_${value}`] ?? (value.startsWith('UE_') ? registry.installations[value.slice(3)] : undefined);
            return Effect.succeed({ folder: Option.fromUndefinedOr(location), candidateStamps: location === undefined ? registry.stampFiles : [...registry.stampFiles, versionFile(location)] });
        }),
    );

const inspectEngineRoot = Effect.fnUntraced(function* (descriptor: string, association: string, registry: HostRegistry, root: string, candidateStamps: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const buildVersionFile = versionFile(root);
    const parsedVersion = yield* fs.readFileString(buildVersionFile).pipe(
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${descriptor} associates the engine at ${root}, which holds no Engine/Build/Build.version`)),
        Effect.flatMap((raw) => Schema.decodeEffect(BuildVersion)(raw).pipe(Effect.map((decoded) => ({ raw, decoded })))),
        Effect.result,
    );
    return yield* Result.match(parsedVersion, {
        onFailure: (error) => Effect.succeed({ found: false as const, stampFiles: Array.dedupe([...candidateStamps, buildVersionFile]), error }),
        onSuccess: Effect.fnUntraced(function* ({ raw, decoded }) {
            const version = `${decoded.MajorVersion}.${decoded.MinorVersion}`;
            const [installedBuild, compiler] = yield* Effect.all([fs.exists(join(root, 'Engine', 'Build', 'InstalledBuild.txt')), registry.hostPlatform === 'darwin' ? readDarwinCompilerIdentity() : readLinuxCompilerIdentity(root)], { concurrency: 'unbounded' });
            const identity = [association, raw, compiler.text].join('\n');
            return {
                found: true as const,
                project: descriptor,
                association,
                root,
                version,
                identity,
                digest: hash('sha256', identity),
                platform: registry.hostName,
                saved: join(installedBuild ? join(registry.settings, 'UnrealEngine', version) : join(root, 'Engine'), 'Saved'),
                binaries: join(root, 'Engine', 'Binaries', registry.hostName),
                scripts: join(root, 'Engine', 'Build', 'BatchFiles'),
                stampFiles: Array.dedupe([...candidateStamps, buildVersionFile, ...compiler.stampFiles]),
            } satisfies engine;
        }),
    });
});

const inspectEngine = Effect.fnUntraced(function* (descriptor: string, association: string, preloaded?: Option.Option<HostRegistry>) {
    const registryOption = preloaded ?? (yield* loadHostRegistry());
    return yield* Option.match(registryOption, {
        onNone: () => Effect.succeed({ found: false as const, stampFiles: Array.empty<string>(), error: new Cause.UnknownError(platform, `${platform} is no supported Unreal Engine host; supported: ${PLATFORMS.join(', ')}`) }),
        onSome: Effect.fnUntraced(function* (registry) {
            const { folder, candidateStamps } = yield* resolveLocation(descriptor, association, registry);
            return yield* Option.match(folder, {
                onNone: () => {
                    const refusal = association === '' ? 'names no engine, and no engine tree encloses it' : `names engine "${association}", which Install.ini and LauncherInstalled.dat under ${registry.settings} do not list`;
                    return Effect.succeed({ found: false as const, stampFiles: Array.dedupe(candidateStamps), error: new Cause.NoSuchElementError(`${descriptor} ${refusal}`) });
                },
                onSome: (root) => inspectEngineRoot(descriptor, association, registry, root, candidateStamps),
            });
        }),
    });
});

const findEngine = Effect.fnUntraced(function* (descriptor: string) {
    const fs = yield* FileSystem.FileSystem;
    const { EngineAssociation } = yield* Effect.flatMap(fs.readFileString(descriptor), Schema.decodeEffect(Project));
    const inspected = yield* inspectEngine(descriptor, EngineAssociation);
    return inspected.found ? inspected : yield* inspected.error;
});

const probeEngine = Effect.fnUntraced(function* (descriptor: string, association: string, registry?: Option.Option<HostRegistry>) {
    const inspected = yield* inspectEngine(descriptor, association, registry);
    return inspected.found ? { found: true as const, version: inspected.version, digest: inspected.digest, stampFiles: inspected.stampFiles } : { found: false as const, stampFiles: inspected.stampFiles };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const engine = Object.assign(findEngine, {
    environment: ENVIRONMENT_VARIABLES,
    platforms: PLATFORMS,
    registry: loadHostRegistry,
    probe: probeEngine,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { engine };
