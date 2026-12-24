import { hash } from 'node:crypto';
import { homedir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { platform } from 'node:process';
import { normalizePath } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, Data, Effect, FileSystem, Match, Option, Order, Predicate, Record, Schema, String, Struct } from 'effect';
import { UserDirectories } from 'effect/persistence';
import { Manifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const RELEASE = /^(?:UE_)?(?<release>\d+\.\d+)(?:$|[+\-.])/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Launcher = Manifest.fromJson(Schema.Struct({ InstallationList: Schema.Array(Schema.Struct({ AppName: Schema.String, InstallLocation: Schema.String })) }));
const decodeRegistry = Schema.decodeUnknownEffect(Schema.Struct({ Installations: Schema.Record(Schema.String, Schema.String) }));
const decodeBuildVersion = Schema.decodeEffect(Manifest.fromJson(Schema.Struct({ MajorVersion: Schema.Int, MinorVersion: Schema.Int })));

class Engine extends Data.Class<{ readonly project: string; readonly root: string; readonly version: string; readonly identity: string; readonly host: string; readonly saved: string; readonly stampFiles: readonly string[] }> {
    get digest() {
        return hash('sha256', this.identity);
    }
    get binaries() {
        return join(this.root, 'Engine', 'Binaries', this.host);
    }
    get scripts() {
        return buildFile(this.root, 'BatchFiles');
    }

    // --- [HOSTS]

    static readonly environment = ['DEVELOPER_DIR', 'LINUX_MULTIARCH_ROOT', 'XDG_CONFIG_HOME'];
    static readonly order: Order.Order<string> = Order.mapInput(Order.Array(Order.Number), (release) => release.split('.').map(Number));
    static readonly hosts = {
        darwin: {
            name: 'Mac',
            platforms: ['Mac'],
            shared: '/Users/Shared/Epic Games',
            settings: Effect.sync(() => join(homedir(), 'Library', 'Application Support', 'Epic')),
            compiler: Effect.fnUntraced(function* (root: string) {
                const fs = yield* FileSystem.FileSystem;
                const link = '/var/db/xcode_select_link';
                const developer = yield* Config.NonEmptyString('DEVELOPER_DIR').pipe(
                    Effect.catch(() => Effect.map(fs.readLink(link), (target) => resolve(dirname(link), target))),
                    Effect.orElseSucceed(() => '/Applications/Xcode.app/Contents/Developer'),
                );
                const files = [resolve(developer, '..', 'version.plist'), join(root, 'Engine', 'Config', 'Mac', 'Mac_SDK.json')];
                return { text: Array.getSomes(yield* Effect.forEach(files, NxWorkspace.read, { concurrency: 'unbounded' })).join('\n'), stampFiles: [link, ...files] };
            }),
        },
        linux: {
            name: 'Linux',
            platforms: ['Linux', 'LinuxArm64'],
            shared: undefined,
            settings: Effect.orElseSucceed(UserDirectories.make({ platform: 'linux' }).config('Epic'), () => join(homedir(), '.config', 'Epic')),
            compiler: Effect.fnUntraced(function* (root: string) {
                const multiarch = yield* Config.option(Config.NonEmptyString('LINUX_MULTIARCH_ROOT'));
                const file = Option.match(multiarch, { onSome: (folder) => join(folder, 'ToolchainVersion.txt'), onNone: () => join(root, 'Engine', 'Config', 'Linux', 'Linux_SDK.json') });
                const content = yield* NxWorkspace.read(file);
                return { text: Option.getOrElse(content, () => Option.match(multiarch, { onSome: basename, onNone: () => '' })), stampFiles: [file] };
            }),
        },
    };

    static readonly release = (version: string | undefined) => Option.fromNullishOr(RELEASE.exec(version?.trim() ?? '')?.groups?.['release']);
    static readonly platforms = (allowed: readonly string[] | undefined, denied: readonly string[] = []) => Struct.keys(Engine.hosts).filter((host) => Engine.hosts[host].platforms.some((name) => allowed?.includes(name) ?? true) && !Engine.hosts[host].platforms.some((name) => denied.includes(name)));

    // --- [RESOLUTION]

    static readonly #locate = Effect.fnUntraced(function* (project: string, rawAssociation: string) {
        const fs = yield* FileSystem.FileSystem;
        const association = rawAssociation.trim();
        const [, host] = yield* Record.findFirst(Engine.hosts, (_, key) => key === platform).pipe(Effect.fromOption(() => NxError.of({ _tag: 'Unsupported', expected: Struct.keys(Engine.hosts).join(' | '), actual: platform }, project)));
        const epic = yield* host.settings;
        const { located, searched } = yield* Match.value(association).pipe(
            Match.when('', () => {
                const chain = NxWorkspace.ancestors(project);
                return Effect.findFirst(chain, (at) => fs.exists(buildFile(at))).pipe(Effect.map((found) => ({ located: found, searched: chain.map((at) => buildFile(at)) })));
            }),
            Match.when(Predicate.or(String.includes('/'), String.includes('\\')), (value) => Effect.succeed({ located: Option.some(resolve(dirname(project), normalizePath(value))), searched: [] })),
            Match.orElse(
                Effect.fnUntraced(function* (value: string) {
                    const ini = join(epic, 'UnrealEngine', 'Install.ini');
                    const launcher = join(epic, 'UnrealEngineLauncher', 'LauncherInstalled.dat');
                    const [launched, installed] = yield* Effect.all(
                        [
                            NxWorkspace.decodeFile(Launcher, launcher).pipe(Effect.map(Struct.get('InstallationList')), Effect.orElseSucceed(Array.empty)),
                            fs.readFileString(ini).pipe(Effect.map(Manifest.parseIni), Effect.flatMap(decodeRegistry), Effect.map(Struct.get('Installations')), Effect.orElseSucceed(Record.empty<string, string>)),
                        ],
                        { concurrency: 'unbounded' },
                    );
                    const installations = { ...Record.fromIterableWith(launched, ({ AppName, InstallLocation }) => [AppName, InstallLocation]), ...installed };
                    const release = Engine.release(value);
                    const keys = Array.dedupe([value, ...Array.dedupe([value.replace(/^UE_/v, ''), ...Option.toArray(release)]).flatMap((key) => [key, `UE_${key}`])]);
                    const registered = Array.findFirst(keys, (key) => Option.map(Record.get(installations, key), (at) => resolve(at.trim())));
                    const fallback = Option.all([Option.fromUndefinedOr(host.shared), release]).pipe(Option.map(([folder, v]) => join(folder, `UE_${v}`)));
                    return { located: Option.orElse(registered, () => fallback), searched: [ini, launcher] };
                }),
            ),
        );
        const root = yield* Effect.fromOption(located, () => NxError.of({ _tag: 'Missing', searched }, project));
        const versionFile = buildFile(root);
        const probes = Array.dedupe([...searched, versionFile]);
        const missing = NxError.from({ _tag: 'Missing', searched: probes }, project);
        const text = yield* fs.readFileString(versionFile).pipe(Effect.mapError(missing));
        const [{ MajorVersion, MinorVersion }, installed, identity] = yield* Effect.all([decodeBuildVersion(text).pipe(Effect.mapError(missing)), fs.exists(buildFile(root, 'InstalledBuild.txt')), host.compiler(root)], { concurrency: 'unbounded' });
        const version = `${MajorVersion}.${MinorVersion}`;
        return new Engine({ project, root, version, identity: [association, text, identity.text].join('\n'), host: host.name, saved: join(installed ? join(epic, 'UnrealEngine', version) : join(root, 'Engine'), 'Saved'), stampFiles: Array.dedupe([...probes, ...identity.stampFiles]) });
    });

    static readonly probe = (project: string, association: string) =>
        Engine.#locate(project, association).pipe(
            Effect.map((engine) => ({ engine: Option.some(engine), stampFiles: engine.stampFiles })),
            Effect.catchReasons('NxError', { Missing: ({ searched }) => Effect.succeed({ engine: Option.none<Engine>(), stampFiles: searched ?? [] }), Unsupported: () => Effect.succeed({ engine: Option.none<Engine>(), stampFiles: [] }) }),
        );

    static readonly find = Effect.fnUntraced(function* (project: string) {
        const { EngineAssociation } = yield* NxWorkspace.decodeFile(Manifest.Json, project);
        return yield* Engine.#locate(project, EngineAssociation);
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildFile = (at: string, file = 'Build.version') => join(at, 'Engine', 'Build', file);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
