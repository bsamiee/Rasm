import { hash } from 'node:crypto';
import { homedir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { platform } from 'node:process';
import { normalizePath } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, Data, Effect, FileSystem, Match, Option, Order, Predicate, Record, Schema, String, Struct } from 'effect';
import { UnrealDescriptor } from '#/descriptor';

// --- [VALUES] --------------------------------------------------------------------------

const VERSION = /^(?:UE_)?(?<release>\d+\.\d+)(?:$|[+\-.])/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Launcher = UnrealDescriptor.fromJson(Schema.Struct({ InstallationList: Schema.Array(Schema.Struct({ AppName: Schema.String, InstallLocation: Schema.String })) }));
const decodeRegistry = Schema.decodeUnknownEffect(Schema.Struct({ Installations: Schema.Record(Schema.String, Schema.String) }));
const decodeBuildVersion = Schema.decodeEffect(UnrealDescriptor.fromJson(Schema.Struct({ MajorVersion: Schema.Int, MinorVersion: Schema.Int })));

class UnrealEngine extends Data.Class<{ readonly project: string; readonly root: string; readonly version: string; readonly identity: string; readonly host: (typeof UnrealEngine.hosts)[keyof typeof UnrealEngine.hosts]; readonly searched: readonly string[] }> {
    get saved() {
        const { root, version, host } = this;
        return FileSystem.FileSystem.use((fs) => fs.exists(buildFile(root, 'InstalledBuild.txt'))).pipe(Effect.map((isInstalled) => join(...(isInstalled ? [homedir(), host.settings, 'UnrealEngine', version] : [root, 'Engine']), 'Saved')));
    }
    get scripts() {
        return buildFile(this.root, 'BatchFiles');
    }

    // --- [HOSTS]

    static readonly environment = ['DEVELOPER_DIR', 'LINUX_MULTIARCH_ROOT'];
    static readonly order: Order.Order<string> = Order.mapInput(Order.Array(Order.Number), (release) => release.split('.').map(Number));
    static readonly hosts = {
        darwin: {
            name: 'Mac',
            platforms: ['Mac'],
            installLocation: '/Users/Shared/Epic Games',
            settings: join('Library', 'Application Support', 'Epic'),
            compiler: Effect.fnUntraced(function* (root: string) {
                const fs = yield* FileSystem.FileSystem;
                const link = '/var/db/xcode_select_link';
                const developer = yield* Config.NonEmptyString('DEVELOPER_DIR').pipe(
                    Effect.catch(() => Effect.map(fs.readLink(link), (target) => resolve(dirname(link), target))),
                    Effect.orElseSucceed(() => '/Applications/Xcode.app/Contents/Developer'),
                );
                const files = [resolve(developer, '..', 'version.plist'), join(root, 'Engine', 'Config', 'Mac', 'Mac_SDK.json')];
                return { text: Array.getSomes(yield* Effect.forEach(files, NxWorkspace.readOptional, { concurrency: 'unbounded' })).join('\n'), externalFiles: [link, ...files] };
            }),
        },
        linux: {
            name: 'Linux',
            platforms: ['Linux', 'LinuxArm64'],
            installLocation: undefined,
            settings: join('.config', 'Epic'),
            compiler: Effect.fnUntraced(function* (root: string) {
                const multiarch = yield* Config.option(Config.NonEmptyString('LINUX_MULTIARCH_ROOT'));
                const file = Option.match(multiarch, { onSome: (folder) => join(folder, 'ToolchainVersion.txt'), onNone: () => join(root, 'Engine', 'Config', 'Linux', 'Linux_SDK.json') });
                const content = yield* NxWorkspace.readOptional(file);
                return { text: Option.getOrElse(content, () => Option.match(multiarch, { onSome: basename, onNone: () => '' })), externalFiles: [file] };
            }),
        },
    };

    static readonly parseVersion = (version: string | undefined) => Option.fromNullishOr(VERSION.exec(version ?? '')?.groups?.['release']);
    static readonly platforms = (allowed: readonly string[] | undefined, denied: readonly string[] = []) => Struct.keys(UnrealEngine.hosts).filter((host) => UnrealEngine.hosts[host].platforms.some((name) => allowed?.includes(name) ?? true) && !UnrealEngine.hosts[host].platforms.some((name) => denied.includes(name)));

    // --- [RESOLUTION]

    static readonly #locate = Effect.fnUntraced(function* (project: string, association: string) {
        const fs = yield* FileSystem.FileSystem;
        const [, host] = yield* Record.findFirst(UnrealEngine.hosts, (_, key) => key === platform).pipe(Effect.fromOption(() => NxError.of({ _tag: 'Unsupported', expected: Struct.keys(UnrealEngine.hosts).join(' | '), actual: platform }, project)));
        const { located, searched } = yield* Match.value(association).pipe(
            Match.when('', () => {
                const chain = NxWorkspace.ancestors(project);
                return Effect.findFirst(chain, (folder) => fs.exists(buildFile(folder))).pipe(Effect.map((engineRoot) => ({ located: engineRoot, searched: chain.map((folder) => buildFile(folder)) })));
            }),
            Match.when(Predicate.or(String.includes('/'), String.includes('\\')), (value) => Effect.succeed({ located: Option.some(resolve(dirname(project), normalizePath(value))), searched: [] })),
            Match.orElse(
                Effect.fnUntraced(function* (value: string) {
                    const ini = join(homedir(), host.settings, 'UnrealEngine', 'Install.ini');
                    const launcher = join(homedir(), host.settings, 'UnrealEngineLauncher', 'LauncherInstalled.dat');
                    const [launcherInstallations, registryInstallations] = yield* Effect.all(
                        [
                            NxWorkspace.decodeFile(Launcher, launcher).pipe(Effect.map(Struct.get('InstallationList')), Effect.orElseSucceed(Array.empty)),
                            fs.readFileString(ini).pipe(Effect.map(UnrealDescriptor.parseIni), Effect.flatMap(decodeRegistry), Effect.map(Struct.get('Installations')), Effect.orElseSucceed(Record.empty<string, string>)),
                        ],
                        { concurrency: 'unbounded' },
                    );
                    const installations = Record.mapKeys({ ...Record.fromIterableWith(launcherInstallations, ({ AppName, InstallLocation }) => [AppName, InstallLocation]), ...registryInstallations }, removePrefix);
                    const release = UnrealEngine.parseVersion(value);
                    const registration = Array.findFirst([removePrefix(value), ...Option.toArray(release)], (key) => Option.map(Record.get(installations, key), (installation) => resolve(installation)));
                    const fallback = Option.all([Option.fromUndefinedOr(host.installLocation), release]).pipe(Option.map(([folder, v]) => join(folder, `UE_${v}`)));
                    return { located: Option.orElse(registration, () => fallback), searched: [ini, launcher] };
                }),
            ),
        );
        const root = yield* Effect.fromOption(located, () => NxError.of({ _tag: 'Missing', searched }, project));
        const versionFile = buildFile(root);
        const probes = Array.dedupe([...searched, versionFile]);
        const missing = NxError.from({ _tag: 'Missing', searched: probes }, project);
        const text = yield* fs.readFileString(versionFile).pipe(Effect.mapError(missing));
        const { MajorVersion, MinorVersion } = yield* decodeBuildVersion(text).pipe(Effect.mapError(missing));
        return new UnrealEngine({ project, root, version: `${MajorVersion}.${MinorVersion}`, identity: [association, text].join('\n'), host, searched: probes });
    });

    static readonly probe = (project: string, association: string) =>
        UnrealEngine.#locate(project, association).pipe(
            Effect.flatMap(({ root, version, identity, host, searched }) => Effect.map(host.compiler(root), ({ text, externalFiles }) => ({ engines: [{ version, digest: hash('sha256', [identity, text].join('\n')) }], externalFiles: [...searched, ...externalFiles] }))),
            Effect.catchReasons('NxError', { Missing: ({ searched }) => Effect.succeed({ engines: [], externalFiles: searched ?? [] }), Unsupported: () => Effect.succeed({ engines: [], externalFiles: [] }) }),
        );

    static readonly find = Effect.fnUntraced(function* (project: string) {
        const { EngineAssociation } = yield* NxWorkspace.decodeFile(UnrealDescriptor.Json, project);
        return yield* UnrealEngine.#locate(project, EngineAssociation);
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const removePrefix = String.replace(/^UE_/v, '');
const buildFile = (engineRoot: string, file = 'Build.version') => join(engineRoot, 'Engine', 'Build', file);

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnrealEngine };
