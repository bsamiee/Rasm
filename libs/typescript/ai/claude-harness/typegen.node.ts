import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { systemError } from '@rasm/process/errno';
import { spawn } from '@rasm/process/spawn';
import { ProcessTree } from '@rasm/process/tree';
import { Cause, Config, Effect, Fiber, FileSystem, Function, HashSet, Latch, Option, Path, Record, Result, Schema, Stream } from 'effect';
import { type ChildProcessSpawner, CommandLine } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MOD = {
    'mod/.claude-plugin/plugin.json': '{ "name": "typegen" }',
    'mod/hooks/hooks.json': '{ "modules": ["./register.js"] }',
    'mod/hooks/register.js': 'export function register() {}\n',
} as const;
const DECLARATIONS = { 'claude-code': 'index.d.ts', 'claude-code-tools': 'tools.d.ts' } as const;
const TERMINAL: Record.ReadonlyRecord<string, (argv: readonly [program: string, ...args: readonly string[]]) => Result.Result<readonly [program: string, ...args: readonly string[]], CommandLine.CommandLineError>> = {
    darwin: (argv) => Result.succeed(['script', '-e', '-q', '/dev/null', ...argv]),
    linux: (argv) => Result.map(CommandLine.join(argv), (line) => ['script', '-e', '-q', '-c', line, '/dev/null']),
};

// --- [MODELS] --------------------------------------------------------------------------

const Trusted = Schema.fromJsonString(Schema.Struct({ projects: Schema.Record(Schema.String, Schema.Struct({ hasTrustDialogAccepted: Schema.Literal(true) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const hangUp = Effect.fnUntraced(function* (session: ChildProcessSpawner.ChildProcessHandle) {
    const { processes } = yield* ProcessTree.read;
    yield* Effect.forEach(
        processes.filter(({ parent }) => parent === session.pid),
        ({ pid, command }) =>
            Effect.try({
                try: () => process.kill(pid, 'SIGHUP'),
                catch: (cause) => systemError({ module: 'process', method: 'kill', pathOrDescriptor: command, cause }),
            }).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void)),
        { discard: true },
    );
    return yield* session.exitStatus;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const main = Effect.gen(function* () {
    const [fs, path, root] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.String('NX_WORKSPACE_ROOT')]);
    const terminal = yield* Effect.fromOption(Record.get(TERMINAL, process.platform), () => new Cause.NoSuchElementError(`unsupported platform: ${process.platform}`));
    const folder = yield* fs.makeTempDirectoryScoped({ prefix: 'claude-code-typegen-' }).pipe(Effect.flatMap(fs.realPath));
    const trusted = yield* Schema.encodeEffect(Trusted)({ projects: { [folder]: { hasTrustDialogAccepted: true } } }).pipe(Effect.orDie);
    yield* Effect.forEach(
        Record.toEntries({ ...MOD, '.claude.json': trusted }),
        ([file, text]) => {
            const at = path.join(folder, file);
            return fs.makeDirectory(path.dirname(at), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(at, text)));
        },
        { discard: true },
    );
    const mod = path.join(folder, 'mod');
    const manifest = path.join(mod, '.claude-plugin');
    const declarations = Record.mapKeys(DECLARATIONS, (laid) => path.join('types', laid, 'index.d.ts'));
    const watching = yield* Latch.make();
    const watcher = yield* fs
        .watch(manifest, {
            recursive: true,
            onReady: () => {
                Latch.openUnsafe(watching);
            },
        })
        .pipe(
            Stream.filter((event) => event._tag !== 'Remove' && Record.has(declarations, event.path)),
            Stream.scan(HashSet.empty<string>, (laid, event) => HashSet.add(laid, event.path)),
            Stream.filter((laid) => HashSet.size(laid) === Record.size(declarations)),
            Stream.runHead,
            Effect.forkScoped,
        );
    yield* watching.await;
    const argv = yield* Effect.fromResult(terminal(['claude', '--plugin-dir', mod, '--strict-mcp-config', '--setting-sources', '']));
    const session = yield* Effect.acquireRelease(spawn(argv, { cwd: folder, env: { CLAUDE_CONFIG_DIR: folder }, stdin: 'ignore', stdout: 'ignore', stderr: 'ignore', detached: false }), (started) => Effect.orDie(hangUp(started)));
    const written = yield* watcher.pipe(Fiber.join, Effect.raceFirst(Effect.as(session.exitStatus, Option.none())));
    yield* Effect.fromOption(written, () => new Cause.NoSuchElementError(`session ended before writing: ${Record.keys(declarations).join(', ')}`));
    const into = path.join(root, '.artifacts', 'claude-code');
    yield* fs.makeDirectory(into, { recursive: true });
    yield* Effect.forEach(Record.toEntries(declarations), ([laid, file]) => fs.copyFile(path.join(manifest, laid), path.join(into, file)), { discard: true });
    yield* Effect.logInfo(`declarations: ${into}`);
}).pipe(Effect.scoped);

(import.meta.main ? () => runMain(main.pipe(Effect.provide(layer))) : Function.constVoid)();
