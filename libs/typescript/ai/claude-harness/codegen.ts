import { dirname, join } from 'node:path';
import { spawn } from '@rasm/process/child/spawn';
import { systemError } from '@rasm/process/posix/errno';
import { ProcessTree } from '@rasm/process/tree';
import { Deferred, Effect, Fiber, FileSystem, HashSet, Option, Record, Result, Schema, Stream } from 'effect';
import { type ChildProcessSpawner, CommandLine } from 'effect/process';
import { HarnessError } from '#/errors';
import { Mod } from '#/plugin/mod';

// --- [VALUES] --------------------------------------------------------------------------

const DECLARATIONS = { [Mod.module]: 'index.d.ts', 'claude-code-tools': 'tools.d.ts' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Trusted = Schema.fromJsonString(Schema.Struct({ projects: Schema.Record(Schema.String, Schema.Struct({ hasTrustDialogAccepted: Schema.Literal(true) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeTrusted = Schema.encodeEffect(Trusted);

const TERMINAL: Record.ReadonlyRecord<string, (argv: readonly [program: string, ...args: readonly string[]]) => Result.Result<readonly [program: string, ...args: readonly string[]], CommandLine.CommandLineError>> = {
    darwin: (argv) => Result.succeed(['script', '-e', '-q', '/dev/null', ...argv]),
    linux: (argv) => Result.map(CommandLine.join(argv), (line) => ['script', '-e', '-q', '-c', line, '/dev/null']),
};

const declarations = Effect.fnUntraced(function* ({ program }: { readonly program: string }, folder: string) {
    const fs = yield* FileSystem.FileSystem;
    const terminal = yield* Effect.fromOption(Record.get(TERMINAL, process.platform), () => HarnessError.of({ _tag: 'Unconfigured' }, `platform ${process.platform}`));
    const mod = join(folder, 'mod');
    const trusted = yield* encodeTrusted({ projects: { [folder]: { hasTrustDialogAccepted: true } } }).pipe(Effect.orDie);
    yield* Effect.forEach(
        Record.toEntries({ [join(mod, Mod.manifest)]: '{ "name": "declarations" }', [join(mod, Mod.hooks)]: '{ "modules": ["./register.js"] }', [join(mod, dirname(Mod.hooks), 'register.js')]: 'export function register() {}\n', [join(folder, '.claude.json')]: trusted }),
        ([file, text]) => fs.makeDirectory(dirname(file), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(file, text))),
        { discard: true },
    );
    const laid = Record.mapKeys(DECLARATIONS, (module) => join(Mod.types, module, 'index.d.ts'));
    const ready = yield* Deferred.make<void>();
    const watcher = yield* fs
        .watch(mod, {
            recursive: true,
            onReady: () => {
                Deferred.doneUnsafe(ready, Effect.void);
            },
        })
        .pipe(
            Stream.filter((event) => event._tag !== 'Remove' && Record.has(laid, event.path)),
            Stream.scan(HashSet.empty<string>, (seen, event) => HashSet.add(seen, event.path)),
            Stream.filter((seen) => HashSet.size(seen) === Record.size(laid)),
            Stream.runHead,
            Effect.forkScoped,
        );
    yield* Deferred.await(ready).pipe(Effect.raceFirst(Fiber.join(watcher)));
    const argv = yield* Effect.fromResult(terminal([join(program, 'bin', 'claude'), '--plugin-dir', mod, '--strict-mcp-config', '--setting-sources', '']));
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
    yield* Effect.fromOption(written, () => HarnessError.of({ _tag: 'Failed', event: 'codegen' }, Record.keys(laid).join(', ')));
    return yield* Effect.map(
        Effect.forEach(Record.toEntries(laid), ([at, file]) => Effect.map(fs.readFileString(join(mod, at)), (text) => [file, text] as const)),
        Record.fromEntries,
    );
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export default { '{workspaceRoot}/.artifacts/claude-code/{projectName}': { sources: { program: { package: 'claude-code' } }, make: declarations } };
