import { hash } from 'node:crypto';
import { homedir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { platform } from 'node:process';
import { Array, Cause, Config, Effect, FileSystem, Option, Record, Schema } from 'effect';
import { Ini } from 'effect/encoding';
import { UserDirectories } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

type UnrealPlatform = 'darwin' | 'linux';

interface HostRegistry {
    readonly hostPlatform: UnrealPlatform;
    readonly hostName: 'Mac' | 'Linux';
    readonly settings: string;
    readonly installations: Readonly<Record<string, string>>;
    readonly stampFiles: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATFORMS: readonly UnrealPlatform[] = ['darwin', 'linux'];
const HOST_NAMES: Readonly<Record<UnrealPlatform, 'Mac' | 'Linux'>> = { darwin: 'Mac', linux: 'Linux' };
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

const ancestorDirs = (descriptor: string): readonly string[] =>
    Array.unfold(dirname(descriptor), (dir) => {
        if (dir === '') {
            return Option.none();
        }
        const parent = dirname(dir);
        return Option.some([dir, parent === dir ? '' : parent] as const);
    });

const readOptionalString = (file: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(file).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(''))));

const readCompilerIdentity = Effect.fnUntraced(function* (hostPlatform: UnrealPlatform, engineRoot: string) {
    const fs = yield* FileSystem.FileSystem;
    if (hostPlatform === 'darwin') {
        const developerDir = yield* Config.option(Config.NonEmptyString('DEVELOPER_DIR'));
        if (Option.isSome(developerDir)) {
            const plist = resolve(developerDir.value, '..', 'version.plist');
            const stampFiles: readonly string[] = [plist];
            return { text: yield* readOptionalString(plist), stampFiles };
        }
        const plist = yield* fs.readLink(XCODE_SELECT_LINK).pipe(
            Effect.map((target) => resolve(dirname(XCODE_SELECT_LINK), target, '..', 'version.plist')),
            Effect.orElseSucceed(() => DEFAULT_XCODE_PLIST),
        );
        const stampFiles: readonly string[] = [XCODE_SELECT_LINK, plist];
        return { text: yield* readOptionalString(plist), stampFiles };
    }
    const multiarch = yield* Config.option(Config.NonEmptyString('LINUX_MULTIARCH_ROOT'));
    if (Option.isSome(multiarch)) {
        const toolchainFile = join(multiarch.value, 'ToolchainVersion.txt');
        const stampFiles: readonly string[] = [toolchainFile];
        return { text: (yield* readOptionalString(toolchainFile)) || basename(multiarch.value), stampFiles };
    }
    const sdkFile = join(engineRoot, 'Engine', 'Config', 'Linux', 'Linux_SDK.json');
    const stampFiles: readonly string[] = [sdkFile];
    return { text: yield* readOptionalString(sdkFile), stampFiles };
});

const loadHostRegistry = Effect.fnUntraced(function* (): Effect.fn.Return<Option.Option<HostRegistry>, never, FileSystem.FileSystem> {
    if (platform !== 'darwin' && platform !== 'linux') {
        return Option.none();
    }
    const hostPlatform: UnrealPlatform = platform;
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

const resolveLocation = Effect.fnUntraced(function* (descriptor: string, association: string, registry: HostRegistry) {
    const fs = yield* FileSystem.FileSystem;
    if (association === '') {
        const ancestors = ancestorDirs(descriptor);
        return { folder: yield* Effect.findFirst(ancestors, (at) => fs.exists(versionFile(at))), candidateStamps: ancestors.map(versionFile) };
    }
    if (/[/\\]/u.test(association)) {
        const location = resolve(dirname(descriptor), association);
        const candidateStamps: readonly string[] = [versionFile(location)];
        return { folder: Option.some(location), candidateStamps };
    }
    const location = registry.installations[association] ?? registry.installations[`UE_${association}`] ?? (association.startsWith('UE_') ? registry.installations[association.slice(3)] : undefined);
    return { folder: Option.fromUndefinedOr(location), candidateStamps: location === undefined ? registry.stampFiles : [...registry.stampFiles, versionFile(location)] };
});

const inspectEngine = Effect.fnUntraced(function* (descriptor: string, association: string, preloaded?: Option.Option<HostRegistry>) {
    const fs = yield* FileSystem.FileSystem;
    const registryOption = preloaded ?? (yield* loadHostRegistry());
    if (Option.isNone(registryOption)) {
        return { found: false as const, stampFiles: Array.empty<string>(), error: new Cause.UnknownError(platform, `${platform} is no supported Unreal Engine host; supported: ${PLATFORMS.join(', ')}`) };
    }
    const registry = registryOption.value;
    const { folder, candidateStamps } = yield* resolveLocation(descriptor, association, registry);
    if (Option.isNone(folder)) {
        const refusal = association === '' ? 'names no engine, and no engine tree encloses it' : `names engine "${association}", which Install.ini and LauncherInstalled.dat under ${registry.settings} do not list`;
        return { found: false as const, stampFiles: Array.dedupe(candidateStamps), error: new Cause.NoSuchElementError(`${descriptor} ${refusal}`) };
    }
    const root = folder.value;
    const buildVersionFile = versionFile(root);
    const readVersion = yield* Effect.result(fs.readFileString(buildVersionFile).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${descriptor} associates the engine at ${root}, which holds no Engine/Build/Build.version`))));
    if (readVersion._tag === 'Failure') {
        return { found: false as const, stampFiles: Array.dedupe([...candidateStamps, buildVersionFile]), error: readVersion.failure };
    }
    const decodedVersion = yield* Effect.result(Schema.decodeEffect(BuildVersion)(readVersion.success));
    if (decodedVersion._tag === 'Failure') {
        return { found: false as const, stampFiles: Array.dedupe([...candidateStamps, buildVersionFile]), error: decodedVersion.failure };
    }
    const version = `${decodedVersion.success.MajorVersion}.${decodedVersion.success.MinorVersion}`;
    const [installedBuild, compiler] = yield* Effect.all([fs.exists(join(root, 'Engine', 'Build', 'InstalledBuild.txt')), readCompilerIdentity(registry.hostPlatform, root)], { concurrency: 'unbounded' });
    const identity = [association, readVersion.success, compiler.text].join('\n');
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
    };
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
