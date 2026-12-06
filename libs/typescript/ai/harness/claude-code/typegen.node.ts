import { homedir } from 'node:os';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { classifyErrno } from '@rasm/process/errno';
import { spawn } from '@rasm/process/spawn';
import { ProcessTree } from '@rasm/process/tree';
import { Cause, Config, Effect, Fiber, FileSystem, Latch, Option, Path, PlatformError, Predicate, Record, Result, Schema, Stream } from 'effect';
import { type ChildProcessSpawner, CommandLine } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MOD = {
    '.claude-plugin/plugin.json': '{ "name": "typegen" }',
    'hooks/hooks.json': '{ "modules": ["./register.js"] }',
    'hooks/register.js': 'export function register() {}\n',
} as const;
const TERMINAL: Record.ReadonlyRecord<string, (argv: readonly [program: string, ...args: readonly string[]]) => Result.Result<readonly [program: string, ...args: readonly string[]], CommandLine.CommandLineError>> = {
    darwin: (argv) => Result.succeed(['script', '-e', '-q', '/dev/null', ...argv]),
    linux: (argv) => Result.map(CommandLine.join(argv), (line) => ['script', '-e', '-q', '-c', line, '/dev/null']),
};

// --- [MODELS] --------------------------------------------------------------------------

const Trusted = (root: string) => Schema.fromJsonString(Schema.Struct({ projects: Schema.Struct({ [root]: Schema.Struct({ hasTrustDialogAccepted: Schema.Literal(true) }) }) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const hangUp = Effect.fnUntraced(function* (session: ChildProcessSpawner.ChildProcessHandle) {
    const { processes } = yield* ProcessTree.read;
    yield* Effect.forEach(
        processes.filter(({ parent }) => parent === session.pid),
        ({ pid, command }) =>
            Effect.try({
                try: () => process.kill(pid, 'SIGHUP'),
                catch: (cause) => PlatformError.systemError({ _tag: classifyErrno(Predicate.hasProperty(cause, 'code') && Predicate.isString(cause.code) ? cause.code : undefined), module: 'process', method: 'kill', pathOrDescriptor: command, cause }),
            }).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void)),
        { discard: true },
    );
    return yield* session.exitStatus;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        Effect.gen(function* () {
            const [fs, path, root, configDir] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.String('NX_WORKSPACE_ROOT'), Config.withDefault(Config.String('CLAUDE_CONFIG_DIR'), homedir())]);
            const terminal = yield* Effect.fromOption(Record.get(TERMINAL, process.platform), () => new Cause.NoSuchElementError(`unsupported platform: ${process.platform}`));
            yield* fs.readFileString(path.join(configDir, '.claude.json')).pipe(
                Effect.flatMap(Schema.decodeEffect(Trusted(root))),
                Effect.mapError((cause) => new Cause.UnknownError(cause, `untrusted workspace: ${root}\nfix: run claude in ${root} and accept its trust dialog`)),
            );
            const mod = yield* fs.makeTempDirectoryScoped({ prefix: 'claude-code-typegen-' });
            yield* Effect.forEach(
                Record.toEntries(MOD),
                ([file, text]) => {
                    const at = path.join(mod, file);
                    return fs.makeDirectory(path.dirname(at), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(at, text)));
                },
                { discard: true },
            );
            const manifest = path.join(mod, '.claude-plugin');
            const declarations = path.join('types', 'claude-code', 'index.d.ts');
            const watching = yield* Latch.make();
            const watcher = yield* fs
                .watch(manifest, {
                    recursive: true,
                    onReady: () => {
                        Latch.openUnsafe(watching);
                    },
                })
                .pipe(
                    Stream.filter((event) => event._tag !== 'Remove' && event.path === declarations),
                    Stream.runHead,
                    Effect.forkScoped,
                );
            yield* watching.await;
            const argv = yield* Effect.fromResult(terminal(['claude', '--plugin-dir', mod, '--strict-mcp-config', '--setting-sources', '']));
            const session = yield* Effect.acquireRelease(spawn(argv, { cwd: root, stdin: 'ignore', stdout: 'ignore', stderr: 'ignore', detached: false }), (started) => Effect.orDie(hangUp(started)));
            const written = yield* watcher.pipe(Fiber.join, Effect.raceFirst(Effect.as(session.exitStatus, Option.none())));
            yield* Effect.fromOption(written, () => new Cause.NoSuchElementError(`session ended before writing: ${declarations}`));
            const into = path.join(root, '.artifacts', 'claude-code', path.basename(declarations));
            yield* fs.makeDirectory(path.dirname(into), { recursive: true });
            yield* fs.copyFile(path.join(manifest, declarations), into);
            yield* Effect.logInfo(`declarations: ${into}`);
        }).pipe(Effect.scoped, Effect.provide(layer)),
    );
}
