import { posix } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Console, Effect, FileSystem, Option, Order, Path, Schema, String } from 'effect';
import { ClaudeCodeManifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const SESSIONS = '.in_use';
const INSTALL_SCRIPT = `stage=$1; shift; installed=$(claude plugin install "$@" --json | tail -n 1) && target=$(claude plugin list --json | jq -er --argjson installed "$installed" --arg root "$PWD" '[.[] | select(.id == $installed.pluginId and .scope == $installed.scope and (.projectPath // $root) == $root)][0] | if .readFromFolder then error("Claude Code loads \\($installed.pluginId) in place from \\(.readFromFolder)") else .installPath // error("\\($installed.pluginId) states no installPath") end') && rsync -a --delete --exclude=/${SESSIONS} "$stage"/ "$target"/`;

// --- [TYPES] ---------------------------------------------------------------------------

const decodeInstall = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ pluginId: Schema.String, scope: Schema.String })));
const decodeMarketplaces = Schema.decodeEffect(Schema.fromJsonString(Schema.Array(Schema.Struct({ name: Schema.String }))));
const decodePlugins = Schema.decodeEffect(Schema.fromJsonString(Schema.Array(Schema.Struct({ id: Schema.String, scope: Schema.String, projectPath: Schema.optionalKey(Schema.String), installPath: Schema.optionalKey(Schema.String), readFromFolder: Schema.optionalKey(Schema.String) }))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const claude = (cwd: string, ...args: readonly string[]) => Effect.map(runProcess(['claude', 'plugin', ...args, '--json'], { cwd }), ({ stdout }) => stdout);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const installExecutor = executor(
    Schema.Struct({ marketplace: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Workspace-relative marketplace file listing the plugin' })) }).annotate({ description: 'Installs a Claude Code plugin through claude plugin install, then replaces the installed files with the build' }),
    function* ({ marketplace, __unparsed__ }, { host, project, root, sources, nxJsonConfiguration }) {
        const [fs, path, files] = yield* Effect.all([FileSystem.FileSystem, Path.Path, sources]);
        const manifest = yield* Effect.fromOption(
            Array.findFirst(Array.sortWith(files, String.length, Order.Number), (file) => posix.join(ClaudeCodeManifest.root(file), ClaudeCodeManifest.file) === file),
            () => NxError.of({ _tag: 'Missing', expected: ClaudeCodeManifest.file }, project.name),
        );
        const folder = ClaudeCodeManifest.root(manifest);
        const [{ name }, staged, catalog] = yield* Effect.all([
            NxWorkspace.decodeFile(ClaudeCodeManifest.Json, manifest, { root }),
            install.stage(files.map((file) => [posix.relative(folder, file), path.join(root, file)] as const).filter(([entry]) => NxWorkspace.isContained(entry))),
            Option.fromUndefinedOr(marketplace).pipe(
                Option.map((file) => Effect.map(NxWorkspace.decodeFile(ClaudeCodeManifest.Marketplace, file, { root }), (catalogManifest) => ({ name: catalogManifest.name, file: path.resolve(root, file) }))),
                Effect.transposeOption,
            ),
        ]);
        yield* host(
            Effect.gen(function* () {
                const selection = yield* Option.match(catalog, {
                    onNone: () => Effect.succeed([name]),
                    onSome: (entry) =>
                        claude(root, 'marketplace', 'list').pipe(
                            Effect.flatMap(decodeMarketplaces),
                            Effect.map((added) => (added.some((row) => row.name === entry.name) ? [`${name}@${entry.name}`] : [name, '--marketplace', entry.file])),
                        ),
                });
                const { pluginId, scope } = yield* Effect.flatMap(claude(root, 'install', ...selection, ...__unparsed__), (stdout) => decodeInstall(Array.lastNonEmpty(String.split(stdout.trimEnd(), '\n'))));
                const plugin = (yield* Effect.flatMap(claude(root, 'list'), decodePlugins)).find((row) => row.id === pluginId && row.scope === scope && (row.projectPath === undefined || path.resolve(row.projectPath) === path.resolve(root)));
                const target = yield* plugin?.readFromFolder === undefined
                    ? Effect.fromNullishOr(plugin?.installPath).pipe(Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'installPath' }, pluginId)))
                    : NxError.of({ _tag: 'Refused', detail: `Claude Code loads this plugin in place from ${plugin.readFromFolder}` }, pluginId);
                const sessions = path.join(target, SESSIONS);
                yield* install([[staged, target]], (replacement) => Effect.when(fs.copy(sessions, path.join(replacement, path.relative(target, sessions))), fs.exists(sessions)));
                yield* Console.log(`installed: ${folder} as ${pluginId} in ${target}`);
            }),
            Effect.gen(function* () {
                const stagedFolder = path.join(root, NxWorkspace.cacheRoot(root, nxJsonConfiguration), 'claude-code', name);
                yield* install([[staged, stagedFolder]]);
                return Option.match(catalog, {
                    onNone: () => ({ command: ['sh', '-c', INSTALL_SCRIPT, 'sh', stagedFolder, name, ...__unparsed__] }),
                    onSome: (entry) => ({
                        command: [
                            'sh',
                            '-c',
                            `stage=$1 name=$2 catalog=$3 marketplace=$4; shift 4; claude plugin marketplace list --json | jq -e --arg catalog "$catalog" 'any(.[]; .name == $catalog)' >/dev/null && set -- "$stage" "$name@$catalog" "$@" || set -- "$stage" "$name" --marketplace "$marketplace" "$@"; ${INSTALL_SCRIPT}`,
                            'sh',
                            stagedFolder,
                            name,
                            entry.name,
                            entry.file,
                            ...__unparsed__,
                        ],
                    }),
                });
            }),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installExecutor };
