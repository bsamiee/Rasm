import { posix } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, FileSystem, Option, Order, Path, Schema, String, Struct, UndefinedOr } from 'effect';
import { Manifest } from '#/manifest';
import { Marketplace } from '#/marketplace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SESSIONS = '.in_use';

// --- [MODELS] --------------------------------------------------------------------------

const Scope = Schema.Literals(['user', 'project', 'local']);
const Installed = Schema.Struct({ pluginId: Schema.String, scope: Scope });
const Registered = Schema.Array(Schema.Struct({ name: Schema.String }));
const Plugins = Schema.Array(
    Schema.Struct({
        id: Schema.String,
        scope: Schema.String,
        projectPath: Schema.optionalKey(Schema.String),
        installPath: Schema.optionalKey(Schema.String),
        readFromFolder: Schema.optionalKey(Schema.String),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const claude = (cwd: string, ...args: readonly string[]) => run(['claude', 'plugin', ...args, '--json'], { cwd });
const readInstall = Schema.decodeEffect(Schema.fromJsonString(Installed));
const readMarketplaces = Schema.decodeEffect(Schema.fromJsonString(Registered));
const readPlugins = Schema.decodeEffect(Schema.fromJsonString(Plugins));

// --- [COMPOSITION] ---------------------------------------------------------------------

const install = executor(
    Schema.Struct({
        marketplace: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Workspace-relative marketplace file listing the plugin, added to Claude Code when no marketplace of its name is registered' })),
    }).annotate({
        description: 'Installs a Claude Code plugin through claude plugin install, then replaces the installed files with the build',
    }),
    function* ({ marketplace, __unparsed__ }, { project, root, sources, targetName = 'install' }) {
        const [fs, path, delivery] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.promise(() => import('@rasm/nx/delivery/install'))]);
        const files = yield* sources;
        const manifest = yield* Effect.fromOption(
            Option.map(
                Option.liftPredicate(
                    files.filter((file) => file.endsWith(Manifest.file)),
                    Array.isArrayNonEmpty,
                ),
                Array.min(Order.mapInput(Order.Number, String.length)),
            ),
            () => NxError.of({ _tag: 'Missing', expected: Manifest.file }, `${project.name}:${targetName}`),
        );
        const { name } = yield* Effect.flatMap(fs.readFileString(path.join(root, manifest)), Schema.decodeEffect(Manifest.Named));
        const folder = posix.dirname(posix.dirname(manifest));
        const staged = yield* fs.makeTempDirectoryScoped();
        yield* Effect.forEach(
            files.map((file) => [posix.relative(folder, file), path.join(root, file)] as const).filter(([entry]) => NxWorkspace.isContained(entry)),
            ([entry, source]) => Effect.andThen(fs.makeDirectory(path.dirname(path.join(staged, entry)), { recursive: true }), fs.copyFile(source, path.join(staged, entry))),
            { concurrency: 'unbounded', discard: true },
        );
        const selection = yield* UndefinedOr.match(marketplace, {
            onUndefined: () => Effect.succeed([name]),
            onDefined: Effect.fnUntraced(function* (file) {
                const [catalog, registered] = yield* Effect.all(
                    [Effect.flatMap(fs.readFileString(path.join(root, file)), Schema.decodeEffect(Marketplace.Json)), claude(root, 'marketplace', 'list').pipe(Effect.flatMap(({ stdout }) => readMarketplaces(stdout)))],
                    { concurrency: 'unbounded' },
                );
                return registered.some((row) => row.name === catalog.name) ? [`${name}@${catalog.name}`] : [name, '--marketplace', path.resolve(root, Marketplace.source(file))];
            }),
        });
        const { pluginId, scope } = yield* claude(root, 'install', ...selection, ...__unparsed__).pipe(Effect.flatMap(({ stdout }) => readInstall(Array.lastNonEmpty(String.split(stdout.trimEnd(), '\n')))));
        const plugins = yield* claude(root, 'list').pipe(Effect.flatMap(({ stdout }) => readPlugins(stdout)));
        const found = Array.findFirst(plugins, (row) => row.id === pluginId && row.scope === scope && (scope === 'user' || (row.projectPath !== undefined && path.resolve(row.projectPath) === path.resolve(root))));
        const inPlace = Option.flatMapNullishOr(found, Struct.get('readFromFolder'));
        if (Option.isSome(inPlace)) {
            return yield* NxError.of({ _tag: 'Refused', detail: `Claude Code loads this plugin in place from ${inPlace.value}` }, pluginId);
        }
        const target = yield* Effect.fromOption(
            Option.flatMapNullishOr(found, Struct.get('installPath')),
            () => NxError.of({ _tag: 'Missing', expected: 'installPath' }, pluginId),
        );
        const sessions = path.join(target, SESSIONS);
        yield* delivery.install([[staged, target]], (at) => Effect.when(fs.copy(sessions, path.join(at, SESSIONS)), fs.exists(sessions)));
        yield* Console.log(`installed: ${folder} as ${pluginId} in ${target}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
