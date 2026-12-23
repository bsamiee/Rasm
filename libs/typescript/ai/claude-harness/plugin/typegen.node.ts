import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { spawn } from '@rasm/process/child/spawn';
import { systemError } from '@rasm/process/posix/errno';
import { ProcessTree } from '@rasm/process/tree';
import { Config, Deferred, Effect, Fiber, FileSystem, HashSet, Option, Path, Record, Result, Schema, Stdio, Stream } from 'effect';
import { type ChildProcessSpawner, CommandLine } from 'effect/process';
import { HarnessError } from '#/errors';
import { Mod } from '#/plugin/mod';

// --- [VALUES] --------------------------------------------------------------------------

const DECLARATIONS = { [Mod.module]: 'index.d.ts', 'claude-code-tools': 'tools.d.ts' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Trusted = Schema.fromJsonString(Schema.Struct({ projects: Schema.Record(Schema.String, Schema.Struct({ hasTrustDialogAccepted: Schema.Literal(true) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeArguments = Schema.decodeUnknownEffect(Schema.Tuple([Schema.NonEmptyString, Schema.NonEmptyString]));
const encodeTrusted = Schema.encodeEffect(Trusted);

const TERMINAL: Record.ReadonlyRecord<string, (argv: readonly [program: string, ...args: readonly string[]]) => Result.Result<readonly [program: string, ...args: readonly string[]], CommandLine.CommandLineError>> = {
    darwin: (argv) => Result.succeed(['script', '-e', '-q', '/dev/null', ...argv]),
    linux: (argv) => Result.map(CommandLine.join(argv), (line) => ['script', '-e', '-q', '-c', line, '/dev/null']),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const main = Effect.gen(function* () {
    const [fs, path, project, [output, product]] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.NonEmptyString('NX_TASK_TARGET_PROJECT'), Stdio.Stdio.use(({ args }) => Effect.flatMap(args, decodeArguments))]);
    const terminal = yield* Effect.fromOption(Record.get(TERMINAL, process.platform), () => HarnessError.of({ _tag: 'Unconfigured' }, `platform ${process.platform}`));
    const folder = yield* fs.makeTempDirectoryScoped({ prefix: 'claude-code-typegen-' }).pipe(Effect.flatMap(fs.realPath));
    const mod = path.join(folder, 'mod');
    const trusted = yield* encodeTrusted({ projects: { [folder]: { hasTrustDialogAccepted: true } } }).pipe(Effect.orDie);
    yield* Effect.forEach(
        Record.toEntries({ [path.join(mod, Mod.manifest)]: '{ "name": "typegen" }', [path.join(mod, Mod.hooks)]: '{ "modules": ["./register.js"] }', [path.join(mod, path.dirname(Mod.hooks), 'register.js')]: 'export function register() {}\n', [path.join(folder, '.claude.json')]: trusted }),
        ([file, text]) => fs.makeDirectory(path.dirname(file), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(file, text))),
        { discard: true },
    );
    const declarations = Record.mapKeys(DECLARATIONS, (laid) => path.join(Mod.types, laid, 'index.d.ts'));
    const ready = yield* Deferred.make<void>();
    const watcher = yield* fs
        .watch(mod, {
            recursive: true,
            onReady: () => {
                Deferred.doneUnsafe(ready, Effect.void);
            },
        })
        .pipe(
            Stream.filter((event) => event._tag !== 'Remove' && Record.has(declarations, event.path)),
            Stream.scan(HashSet.empty<string>, (laid, event) => HashSet.add(laid, event.path)),
            Stream.filter((laid) => HashSet.size(laid) === Record.size(declarations)),
            Stream.runHead,
            Effect.forkScoped,
        );
    yield* Deferred.await(ready).pipe(Effect.raceFirst(Fiber.join(watcher)));
    const argv = yield* Effect.fromResult(terminal([path.join(product, 'bin', 'claude'), '--plugin-dir', mod, '--strict-mcp-config', '--setting-sources', '']));
    const session = yield* Effect.acquireRelease(
        spawn(argv, { cwd: folder, env: { CLAUDE_CONFIG_DIR: folder }, stdin: 'ignore', stdout: 'ignore', stderr: 'ignore', detached: false }),
        Effect.fnUntraced(function* (started: ChildProcessSpawner.ChildProcessHandle) {
            const { processes } = yield* ProcessTree.read;
            yield* Effect.forEach(
                processes.filter(({ parent }) => parent === started.pid),
                ({ pid, command }) => Effect.try({ try: () => process.kill(pid, 'SIGHUP'), catch: (cause) => systemError({ module: 'process', method: 'kill', pathOrDescriptor: command, cause }) }).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void)),
                { discard: true },
            );
            return yield* started.exitStatus;
        }, Effect.orDie),
    );
    const written = yield* watcher.pipe(Fiber.join, Effect.raceFirst(Effect.as(session.exitStatus, Option.none())));
    yield* Effect.fromOption(written, () => HarnessError.of({ _tag: 'Failed', event: 'typegen' }, Record.keys(declarations).join(', ')));
    const into = path.join(output, '.artifacts', 'claude-code', project);
    yield* fs.makeDirectory(into, { recursive: true });
    yield* Effect.forEach(Record.toEntries(declarations), ([laid, file]) => fs.copyFile(path.join(mod, laid), path.join(into, file)), { discard: true });
}).pipe(Effect.scoped);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(main.pipe(Effect.provide(layer)));
