import { hash } from 'node:crypto';
import { homedir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { platform } from 'node:process';
import { paths } from '@rasm/nx/paths';
import { Array, Config, Data, Effect, FileSystem, Match, Option, Record, Schema, Struct } from 'effect';
import { Ini } from 'effect/encoding';
import { UserDirectories } from 'effect/persistence';
import { UnrealError } from '#/errors';
import { Manifest } from '#/manifest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const XCODE_SELECT_LINK = '/var/db/xcode_select_link';

// --- [MODELS] --------------------------------------------------------------------------

const Launcher = Schema.fromJsonString(Schema.Struct({ InstallationList: Schema.Array(Schema.Struct({ AppName: Schema.String, InstallLocation: Schema.String })) }));
const Registry = Schema.Struct({ Installations: Schema.Record(Schema.String, Schema.String) });
const BuildVersion = Schema.fromJsonString(Schema.Struct({ MajorVersion: Schema.Int, MinorVersion: Schema.Int }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const versionFile = (at: string) => join(at, 'Engine', 'Build', 'Build.version');

const readOptional = (file: string) =>
    FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
    );

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Data.Class<{
    readonly project: string;
    readonly association: string;
    readonly root: string;
    readonly version: string;
    readonly identity: string;
    readonly host: string;
    readonly saved: string;
    readonly stampFiles: readonly string[];
}> {
    // --- [DERIVED]

    get digest() {
        return hash('sha256', this.identity);
    }
    get binaries() {
        return join(this.root, 'Engine', 'Binaries', this.host);
    }
    get scripts() {
        return join(this.root, 'Engine', 'Build', 'BatchFiles');
    }

    // --- [HOSTS]

    static readonly environment = ['DEVELOPER_DIR', 'LINUX_MULTIARCH_ROOT', 'XDG_CONFIG_HOME'];
    static readonly hosts = {
        darwin: {
            name: 'Mac',
            platforms: ['Mac'],
            settings: Effect.sync(() => join(homedir(), 'Library', 'Application Support', 'Epic')),
            compiler: Effect.fnUntraced(function* () {
                const fs = yield* FileSystem.FileSystem;
                const developer = yield* Config.NonEmptyString('DEVELOPER_DIR').pipe(
                    Effect.catch(() => Effect.map(fs.readLink(XCODE_SELECT_LINK), (target) => resolve(dirname(XCODE_SELECT_LINK), target))),
                    Effect.orElseSucceed(() => '/Applications/Xcode.app/Contents/Developer'),
                );
                const plist = resolve(developer, '..', 'version.plist');
                return { text: yield* readOptional(plist), stampFiles: [XCODE_SELECT_LINK, plist] };
            }),
        },
        linux: {
            name: 'Linux',
            platforms: ['Linux', 'LinuxArm64'],
            settings: UserDirectories.make({ platform: 'linux' })
                .config('Epic')
                .pipe(Effect.orElseSucceed(() => join(homedir(), '.config', 'Epic'))),
            compiler: Effect.fnUntraced(function* (root: string) {
                const multiarch = yield* Config.option(Config.NonEmptyString('LINUX_MULTIARCH_ROOT'));
                const file = Option.match(multiarch, { onSome: (folder) => join(folder, 'ToolchainVersion.txt'), onNone: () => join(root, 'Engine', 'Config', 'Linux', 'Linux_SDK.json') });
                return { text: Option.orElse(yield* readOptional(file), () => Option.map(multiarch, basename)), stampFiles: [file] };
            }),
        },
    };

    static readonly platforms = (names: readonly string[]) => Struct.keys(Engine.hosts).filter((host) => Engine.hosts[host].platforms.some((name) => names.includes(name)));

    // --- [RESOLUTION]

    static readonly #locate = Effect.fnUntraced(function* (project: string, association: string) {
        const fs = yield* FileSystem.FileSystem;
        const [, { name, settings, compiler }] = yield* Effect.fromOption(
            Record.findFirst(Engine.hosts, (_, key) => key === platform),
            () => UnrealError.of({ _tag: 'UnsupportedHost', platform }, project)(),
        );
        const epic = yield* settings;
        const [ini, launcher, chain] = [join(epic, 'UnrealEngine', 'Install.ini'), join(epic, 'UnrealEngineLauncher', 'LauncherInstalled.dat'), paths.dirChain(dirname(project))];
        const registry = Effect.all(
            [
                fs.readFileString(launcher).pipe(
                    Effect.flatMap(Schema.decodeEffect(Launcher)),
                    Effect.map(({ InstallationList }) => Record.fromIterableWith(InstallationList, ({ AppName, InstallLocation }) => [AppName, InstallLocation])),
                    Effect.orElseSucceed(Record.empty<string, string>),
                ),
                fs.readFileString(ini).pipe(Effect.map(Ini.parse), Effect.flatMap(Schema.decodeUnknownEffect(Registry)), Effect.map(Struct.get('Installations')), Effect.orElseSucceed(Record.empty<string, string>)),
            ],
            { concurrency: 'unbounded' },
        ).pipe(Effect.map(([launched, installed]) => ({ ...launched, ...installed })));
        const { located, searched } = yield* Match.value(association).pipe(
            Match.when('', () =>
                Effect.map(
                    Effect.findFirst(chain, (at) => fs.exists(versionFile(at))),
                    (found) => ({ located: found, searched: chain.map(versionFile) }),
                ),
            ),
            Match.when(
                (value) => /[/\\]/u.test(value),
                (value) => Effect.succeed({ located: Option.some(resolve(dirname(project), value)), searched: [] }),
            ),
            Match.orElse((value) => Effect.map(registry, (installations) => ({ located: Array.findFirst([value, `UE_${value}`, value.replace(/^UE_/u, '')], (key) => Record.get(installations, key)), searched: [ini, launcher] }))),
        );
        const root = yield* Effect.fromOption(located, () => UnrealError.of({ _tag: 'Missing', searched }, project)());
        const missing = UnrealError.of({ _tag: 'Missing', searched: Array.dedupe([...searched, versionFile(root)]) }, project);
        const [text, installed, identity] = yield* Effect.all([fs.readFileString(versionFile(root)).pipe(Effect.mapError(missing)), fs.exists(join(root, 'Engine', 'Build', 'InstalledBuild.txt')), compiler(root)], { concurrency: 'unbounded' });
        const { MajorVersion, MinorVersion } = yield* Schema.decodeEffect(BuildVersion)(text).pipe(Effect.mapError(missing));
        const version = `${MajorVersion}.${MinorVersion}`;
        return new Engine({
            project,
            association,
            root,
            version,
            identity: [association, text, Option.getOrElse(identity.text, () => '')].join('\n'),
            host: name,
            saved: join(installed ? join(epic, 'UnrealEngine', version) : join(root, 'Engine'), 'Saved'),
            stampFiles: Array.dedupe([...searched, versionFile(root), ...identity.stampFiles]),
        });
    });

    static readonly probe = (project: string, association: string) =>
        Engine.#locate(project, association).pipe(
            Effect.map((engine) => ({ engine: Option.some(engine), stampFiles: engine.stampFiles })),
            Effect.catchReason(
                'UnrealError',
                'Missing',
                ({ searched }) => Effect.succeed({ engine: Option.none<Engine>(), stampFiles: searched }),
                () => Effect.succeed({ engine: Option.none<Engine>(), stampFiles: Array.empty<string>() }),
            ),
        );

    static readonly find = Effect.fnUntraced(function* (project: string) {
        const fs = yield* FileSystem.FileSystem;
        const { EngineAssociation } = yield* Effect.flatMap(fs.readFileString(project), (text) => Manifest.read(text, project));
        return yield* Engine.#locate(project, EngineAssociation);
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
