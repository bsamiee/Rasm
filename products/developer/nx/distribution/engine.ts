import { homedir } from 'node:os';
import { resolve } from 'node:path';
import { argv, platform } from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, Cause, Config, Console, Effect, FileSystem, Option, Path, Record, Schema } from 'effect';
import { Ini } from 'effect/encoding';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [MODELS] --------------------------------------------------------------------------

const Project = Schema.fromJsonString(Schema.Struct({ EngineAssociation: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed(''))) }));
const Launcher = Schema.fromJsonString(Schema.Struct({ InstallationList: Schema.Array(Schema.Struct({ AppName: Schema.String, InstallLocation: Schema.String })) }));
const Registry = Schema.Struct({ Installations: Schema.Record(Schema.String, Schema.String) });
const Sdk = Schema.fromJsonString(Schema.Struct({ MainVersion: Schema.String }));
const Version = Schema.fromJsonString(Schema.Struct({ MajorVersion: Schema.Int, MinorVersion: Schema.Int }));

// --- [HOSTS] ---------------------------------------------------------------------------

const UNREAL: Partial<Record<NodeJS.Platform, { readonly name: string; readonly settings: readonly string[]; readonly compiler: (root: string) => Effect.Effect<Array.NonEmptyReadonlyArray<string>, Error, FileSystem.FileSystem | Path.Path> }>> = {
    darwin: { name: 'Mac', settings: ['Library', 'Application Support', 'Epic'], compiler: () => Effect.succeed(['xcrun', 'clang'] as const) },
    linux: {
        name: 'Linux',
        settings: ['.config', 'Epic'],
        compiler: Effect.fnUntraced(function* (root: string) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const bundled = Effect.map(Effect.flatMap(fs.readFileString(path.join(root, 'Engine', 'Config', 'Linux', 'Linux_SDK.json')), Schema.decodeEffect(Sdk)), ({ MainVersion }) => path.join(root, 'Engine', 'Extras', 'ThirdPartyNotUE', 'SDKs', 'HostLinux', 'Linux_x64', MainVersion));
            const sdk = yield* Effect.catch(Config.NonEmptyString('LINUX_MULTIARCH_ROOT'), () => bundled);
            return [path.join(sdk, 'x86_64-unknown-linux-gnu', 'bin', 'clang')] as const;
        }),
    },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const findEngine = Effect.fnUntraced(function* (descriptor: string) {
    const [fs, path, spawner] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
    const host = yield* Effect.mapError(Effect.fromNullishOr(UNREAL[platform]), (cause) => new Cause.UnknownError(cause, `${platform} is no supported Unreal Engine host; supported: ${Object.keys(UNREAL).join(', ')}`));
    const settings = path.join(homedir(), ...host.settings);
    const { EngineAssociation: association } = yield* Effect.flatMap(fs.readFileString(descriptor), Schema.decodeEffect(Project));
    const { Installations } = yield* fs.readFileString(path.join(settings, 'UnrealEngine', 'Install.ini')).pipe(
        Effect.flatMap((text) => Schema.decodeUnknownEffect(Registry)(Ini.parse(text))),
        Effect.orElseSucceed(() => ({ Installations: {} })),
    );
    const { InstallationList } = yield* fs.readFileString(path.join(settings, 'UnrealEngineLauncher', 'LauncherInstalled.dat')).pipe(
        Effect.flatMap(Schema.decodeEffect(Launcher)),
        Effect.orElseSucceed(() => ({ InstallationList: [] })),
    );
    const installations: Readonly<Record<string, string>> = { ...Record.fromIterableWith(InstallationList, ({ AppName, InstallLocation }) => [AppName, InstallLocation]), ...Installations };
    const versionFile = (at: string) => path.join(at, 'Engine', 'Build', 'Build.version');
    const ancestors = descriptor.split(path.sep).map((_, depth) => path.resolve(descriptor, ...Array.makeBy(depth + 1, () => '..')));
    const location = /[/\\]/u.test(association) ? path.resolve(path.dirname(descriptor), association) : (installations[association] ?? installations[`UE_${association}`]);
    const folder = association === '' ? yield* Effect.findFirst(ancestors, (at) => fs.exists(versionFile(at))) : Option.fromUndefinedOr(location);
    const refusal = association === '' ? 'names no engine, and no engine tree encloses it' : `names engine "${association}", which Install.ini and LauncherInstalled.dat under ${settings} do not list`;
    const root = yield* Effect.mapError(Effect.fromOption(folder), (cause) => new Cause.UnknownError(cause, `${descriptor} ${refusal}`));
    const text = yield* Effect.mapError(fs.readFileString(versionFile(root)), (cause) => new Cause.UnknownError(cause, `${descriptor} associates the engine at ${root}, which holds no Engine/Build/Build.version`));
    const { MajorVersion, MinorVersion } = yield* Schema.decodeEffect(Version)(text);
    const version = `${MajorVersion}.${MinorVersion}`;
    const user = (yield* fs.exists(path.join(root, 'Engine', 'Build', 'InstalledBuild.txt'))) ? path.join(settings, 'UnrealEngine', version) : path.join(root, 'Engine');
    const compiler = Effect.flatMap(host.compiler(root), ([command, ...args]) => spawner.lines(ChildProcess.make(command, [...args, '--version'])));
    const identity = Effect.map(compiler, (lines) => [text, ...Array.take(lines, 1)].join(''));
    return { project: descriptor, association, root, identity, platform: host.name, version, saved: path.join(user, 'Saved'), binaries: path.join(root, 'Engine', 'Binaries', host.name), scripts: path.join(root, 'Engine', 'Build', 'BatchFiles') };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        findEngine(resolve(argv[2] ?? '')).pipe(
            Effect.flatMap(({ association, identity }) => Effect.map(identity, (read) => [association, read].join('\n'))),
            Effect.orElseSucceed(() => 'absent'),
            Effect.flatMap(Console.log),
            Effect.provide(layer),
        ),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { findEngine, UNREAL };
