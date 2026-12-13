import { posix } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, FileSystem, Order, Path, Schema, String, UndefinedOr } from 'effect';
import { Manifest } from '#/manifest';
import { Marketplace } from '#/marketplace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SESSIONS = '.in_use';

// --- [MODELS] --------------------------------------------------------------------------

const Installed = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ pluginId: Schema.String, scope: Schema.Literals(['user', 'project', 'local']) })));
const Registered = Schema.decodeEffect(Schema.fromJsonString(Schema.Array(Schema.Struct({ name: Schema.String }))));
const Plugins = Schema.decodeEffect(
    Schema.fromJsonString(
        Schema.Array(
            Schema.Struct({
                id: Schema.String,
                scope: Schema.String,
                projectPath: Schema.optionalKey(Schema.String),
                installPath: Schema.optionalKey(Schema.String),
                readFromFolder: Schema.optionalKey(Schema.String),
            }),
        ),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const claude = (cwd: string, ...args: readonly string[]) => Effect.map(run(['claude', 'plugin', ...args, '--json'], { cwd }), ({ stdout }) => stdout);

// --- [COMPOSITION] ---------------------------------------------------------------------

const install = executor(
    Schema.Struct({
        marketplace: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Workspace-relative marketplace file listing the plugin, added to Claude Code when no marketplace of its name is registered' })),
    }).annotate({
        description: 'Installs a Claude Code plugin through claude plugin install, then replaces the installed files with the build',
    }),
    function* ({ marketplace, __unparsed__ }, { project, root, sources, targetName = 'install' }) {
        const [fs, path, delivery, files] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.promise(() => import('@rasm/nx/delivery/install')), sources]);
        const manifest = yield* Effect.fromOption(
            Array.findFirst(Array.sort(files, Order.mapInput(Order.Number, String.length)), (file) => file.endsWith(Manifest.file)),
            () => NxError.of({ _tag: 'Missing', expected: Manifest.file }, `${project.name}:${targetName}`),
        );
        const folder = Manifest.root(manifest);
        const [{ name }, staged] = yield* Effect.all([
            NxWorkspace.decodeFile(Manifest.Json, manifest, { root }),
            delivery.install.stage(files.map((file) => [posix.relative(folder, file), path.join(root, file)] as const).filter(([entry]) => NxWorkspace.isContained(entry))),
        ]);
        const selection = yield* UndefinedOr.match(marketplace, {
            onUndefined: () => Effect.succeed([name]),
            onDefined: (file) =>
                Effect.map(
                    Effect.all([NxWorkspace.decodeFile(Marketplace.Json, file, { root }), Effect.flatMap(claude(root, 'marketplace', 'list'), Registered)], { concurrency: 'unbounded' }),
                    ([catalog, registered]) => (registered.some((row) => row.name === catalog.name) ? [`${name}@${catalog.name}`] : [name, '--marketplace', path.resolve(root, Marketplace.origin(file))]),
                ),
        });
        const { pluginId, scope } = yield* Effect.flatMap(claude(root, 'install', ...selection, ...__unparsed__), (stdout) => Installed(Array.lastNonEmpty(String.split(stdout.trimEnd(), '\n'))));
        const held = (yield* Effect.flatMap(claude(root, 'list'), Plugins)).find((row) => row.id === pluginId && row.scope === scope && (scope === 'user' || (row.projectPath !== undefined && path.resolve(row.projectPath) === path.resolve(root))));
        const target = yield* held?.readFromFolder === undefined
            ? Effect.fromNullishOr(held?.installPath).pipe(Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'installPath' }, pluginId)))
            : NxError.of({ _tag: 'Refused', detail: `Claude Code loads this plugin in place from ${held.readFromFolder}` }, pluginId);
        const sessions = path.join(target, SESSIONS);
        yield* delivery.install([[staged, target]], (at) => Effect.when(fs.copy(sessions, path.join(at, SESSIONS)), fs.exists(sessions)));
        yield* Console.log(`installed: ${folder} as ${pluginId} in ${target}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
