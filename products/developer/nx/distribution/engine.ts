import { homedir } from 'node:os';
import { resolve } from 'node:path';
import { argv, platform } from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, Cause, Config, Console, Effect, FileSystem, Option, Path, Record, Schema, Stream, String } from 'effect';
import { Ini } from 'effect/encoding';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';

// --- [MODELS] --------------------------------------------------------------------------

const Association = Schema.Struct({ EngineAssociation: Schema.OptionFromOptionalKey(Schema.String) });
const Engined = Schema.fromJsonString(Association);
const Launcher = Schema.fromJsonString(Schema.Struct({ InstallationList: Schema.Array(Schema.Struct({ AppName: Schema.String, InstallLocation: Schema.String })) }));
const Registered = Schema.Struct({ Installations: Schema.Record(Schema.String, Schema.String) });
const Sdk = Schema.fromJsonString(Schema.Struct({ MainVersion: Schema.String }));
const Built = Schema.fromJsonString(Schema.Struct({ MajorVersion: Schema.Int, MinorVersion: Schema.Int }));

// --- [HOSTS] ---------------------------------------------------------------------------

const UNREAL: Partial<Record<NodeJS.Platform, { readonly name: string; readonly settings: readonly string[]; readonly compiler: (root: string) => Effect.Effect<Array.NonEmptyReadonlyArray<string>, Error, FileSystem.FileSystem | Path.Path> }>> = {
    darwin: { name: 'Mac', settings: ['Library', 'Application Support', 'Epic'], compiler: () => Effect.succeed(['xcrun', 'clang'] as const) },
    linux: {
        name: 'Linux',
        settings: ['.config', 'Epic'],
        compiler: Effect.fnUntraced(function* (root: string) {
            const [fs, path, stated] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('LINUX_MULTIARCH_ROOT'))]);
            const bundled = Effect.map(Effect.flatMap(fs.readFileString(path.join(root, 'Engine', 'Config', 'Linux', 'Linux_SDK.json')), Schema.decodeEffect(Sdk)), ({ MainVersion }) => path.join(root, 'Engine', 'Extras', 'ThirdPartyNotUE', 'SDKs', 'HostLinux', 'Linux_x64', MainVersion));
            const sdk = yield* Option.match(stated, { onNone: () => bundled, onSome: Effect.succeed });
            return [path.join(sdk, 'x86_64-unknown-linux-gnu', 'bin', 'clang')] as const;
        }),
    },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const engine = Effect.fnUntraced(function* (descriptor: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const host = yield* Effect.mapError(Effect.fromNullishOr(UNREAL[platform]), (cause) => new Cause.UnknownError(cause, `${platform} is no supported Unreal Engine host; supported: ${Object.keys(UNREAL).join(', ')}`));
    const settings = path.join(homedir(), ...host.settings);
    const { EngineAssociation } = yield* Effect.flatMap(fs.readFileString(descriptor), Schema.decodeEffect(Engined));
    const named = Option.filter(EngineAssociation, String.isNonEmpty);
    const [registered, launched] = yield* Effect.all([Effect.option(fs.readFileString(path.join(settings, 'UnrealEngine', 'Install.ini'))), Effect.option(fs.readFileString(path.join(settings, 'UnrealEngineLauncher', 'LauncherInstalled.dat')))]);
    const local = yield* Option.match(named, {
        onNone: () =>
            Effect.findFirst(
                Array.unfold(
                    Option.some(path.dirname(descriptor)),
                    Option.map((at: string) => [at, Option.liftPredicate(path.dirname(at), (up) => up !== at)] as const),
                ),
                (at) => fs.exists(path.join(at, 'Engine', 'Build', 'Build.version')),
            ),
        onSome: (key) => Effect.succeed(Option.liftPredicate(path.resolve(path.dirname(descriptor), key), () => /[/\\]/u.test(key))),
    });
    const root = yield* Option.firstSomeOf([
        local,
        Option.flatMap(Option.all([named, Option.flatMap(registered, (text) => Schema.decodeUnknownOption(Registered)(Ini.parse(text)))]), ([key, { Installations }]) => Option.orElse(Record.get(Installations, key), () => Record.get(Installations, `UE_${key}`))),
        Option.flatMap(Option.all([named, Option.flatMap(launched, Schema.decodeOption(Launcher))]), ([key, { InstallationList }]) => Array.findFirst(InstallationList, ({ AppName, InstallLocation }) => (AppName === `UE_${key}` ? Option.some(InstallLocation) : Option.none()))),
    ]).pipe(
        Effect.fromOption(
            () => new Cause.UnknownError(named, Option.match(named, { onNone: () => `${descriptor} names no engine, and no engine tree encloses it`, onSome: (key) => `${descriptor} names engine "${key}", which the engine tree around it, Install.ini, and LauncherInstalled.dat under ${settings} do not list` })),
        ),
    );
    const stamp = yield* Effect.mapError(fs.readFileString(path.join(root, 'Engine', 'Build', 'Build.version')), (cause) => new Cause.UnknownError(cause, `${descriptor} associates the engine at ${root}, which holds no Engine/Build/Build.version`));
    const { MajorVersion, MinorVersion } = yield* Schema.decodeEffect(Built)(stamp);
    const version = `${MajorVersion}.${MinorVersion}`;
    const installed = yield* fs.exists(path.join(root, 'Engine', 'Build', 'InstalledBuild.txt'));
    const user = installed ? path.join(settings, 'UnrealEngine', version) : path.join(root, 'Engine');
    return { root, stamp, platform: host.name, version, saved: path.join(user, 'Saved'), binaries: path.join(root, 'Engine', 'Binaries', host.name), scripts: path.join(root, 'Engine', 'Build', 'BatchFiles'), compiler: host.compiler(root) };
});

const identity = Effect.fnUntraced(function* ({ stamp, compiler }: Effect.Success<ReturnType<typeof engine>>) {
    const [spawner, command] = yield* Effect.all([ChildProcessSpawner.ChildProcessSpawner, Effect.map(compiler, Array.append('--version'))]);
    const reported = yield* Effect.flatMap(
        Stream.runHead(spawner.streamLines(ChildProcess.make(Array.headNonEmpty(command), Array.tailNonEmpty(command)))),
        Effect.fromOption(() => new Cause.UnknownError(command, `${CommandLine.display(command)} printed no line`)),
    );
    return `${stamp}${reported}`;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        Effect.flatMap(engine(resolve(argv[2] ?? '')), identity).pipe(
            Effect.orElseSucceed(() => 'absent'),
            Effect.flatMap(Console.log),
            Effect.provide(layer),
        ),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Association, engine, identity, UNREAL };
