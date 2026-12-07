import { run } from '@rasm/process/run';
import type { Script } from '@rasm/shell/script';
import { Shell } from '@rasm/shell/shell';
import { Array, Cache, Config, Context, Duration, Effect, Exit, FileSystem, Glob, Layer, Option, Order, Path, PlatformError, Predicate, Record, Redacted, Result, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import 'sh-syntax/vendors/wasm_exec';
import { getProcessor } from 'sh-syntax/sync';
import { Engine } from '#/engine';

// --- [TYPES] ---------------------------------------------------------------------------

type Stamp = { readonly file: string; readonly mtime: Option.Option<Date> };
type HostShell = { readonly path: Path.Path; readonly binary: string; readonly variables: Record.ReadonlyRecord<string, string> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const COLLATOR = new Intl.Collator(undefined, { numeric: true });
const BY_MTIME = Order.Struct({ mtime: Option.makeOrder(Order.Date) });

// --- [SERVICES] ------------------------------------------------------------------------

class Bash extends Context.Service<Bash>()('@rasm/claude-harness/session/bash', {
    make: Effect.gen(function* () {
        const [engine, shell, fs, processes, path] = yield* Effect.all([Engine, Shell, FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner, Path.Path]);
        const [{ stdout }, plugin, sessionId] = yield* Effect.all([run(['env', '-0'], { extendEnv: false }), Config.all({ data: Config.String('CLAUDE_PLUGIN_DATA'), pid: Config.String('CLAUDE_PID') }), engine.id], { concurrency: 'unbounded' });
        const variables = Record.fromEntries(
            Array.filterMap(stdout.split('\0'), (entry) =>
                String.indexOf('=')(entry).pipe(
                    Option.filter((at) => at > 0),
                    Option.match({ onNone: () => Result.failVoid, onSome: (at) => Result.succeed([entry.slice(0, at), entry.slice(at + 1)] as const) }),
                ),
            ),
        );
        const { binary, home } = yield* Effect.fromOption(
            Option.all({
                binary: Option.orElse(readVariable(variables, 'CLAUDE_CODE_SHELL'), () => readVariable(variables, 'SHELL')),
                home: Option.orElse(readVariable(variables, 'CLAUDE_CONFIG_DIR'), () => Option.map(readVariable(variables, 'HOME'), (folder) => path.join(folder, '.claude'))),
            }),
            () => PlatformError.badArgument({ module: 'Bash', method: 'make', description: 'unset variable, names SHELL HOME' }),
        );
        const host: HostShell = { path, binary, variables };
        const dialects = path.join(plugin.data, 'dialect', `${plugin.pid}-${sessionId}`);
        yield* Effect.addFinalizer(() => Effect.ignore(fs.remove(dialects, { recursive: true, force: true })));
        const probes = yield* Cache.makeWith(
            (sources: readonly Stamp[]) =>
                Array.match(sources, {
                    onEmpty: () => Effect.map(shell.dialect({ shell: binary, environment: variables }), (dialect) => ({ source: Option.none<string>(), dialect })),
                    onNonEmpty: Effect.fnUntraced(function* (entries) {
                        const text = (yield* Effect.forEach(entries, ({ file }) => Effect.fromResult(CommandLine.join(['.', file])))).join('\n');
                        const source = path.join(dialects, `${SecureRandom.uuidV7Unsafe()}.sh`);
                        yield* fs.writeFileString(source, text);
                        return { source: Option.some(source), dialect: yield* shell.dialect({ shell: binary, environment: variables, source }) };
                    }),
                }),
            { capacity: 1, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) },
        );
        const probed = Effect.gen(function* () {
            const [snapshots, launched, hooks] = yield* Effect.all(
                [
                    listFiles(fs, path, path.join(home, 'shell-snapshots'), `snapshot-${Glob.escape(path.basename(binary))}-*`),
                    Option.match(readVariable(variables, 'CLAUDE_ENV_FILE'), { onNone: () => Effect.succeedNone, onSome: (file) => readStamp(fs, file) }),
                    listFiles(fs, path, path.join(home, 'session-env', sessionId), '*-hook-[0-9]*.sh'),
                ],
                { concurrency: 'unbounded' },
            );
            return yield* Cache.get(probes, [...(Array.isReadonlyArrayNonEmpty(snapshots) ? [Array.max(snapshots, BY_MTIME)] : []), ...Option.toArray(launched), ...hooks]);
        });
        return { shell: (agent: Option.Option<string>) => openShell(engine, processes, host, probed, agent) };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(
        Layer.provideMerge(
            Layer.effect(
                Shell,
                Effect.gen(function* () {
                    const [engine, fs, path] = yield* Effect.all([Engine, FileSystem.FileSystem, Path.Path]);
                    const module = yield* Effect.flatMap(fs.readFile(path.join(engine.plugin.root, 'hooks', 'main.wasm')), engine.compile);
                    return yield* Shell.make({ processor: getProcessor(module) });
                }),
            ),
        ),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readVariable = (variables: Record.ReadonlyRecord<string, string>, name: string) => Option.filter(Record.get(variables, name), String.isNonEmpty);
const readStamp = (fs: FileSystem.FileSystem, file: string) =>
    fs.stat(file).pipe(
        Effect.map(({ type, mtime }) => Option.liftPredicate<Stamp>({ file, mtime }, () => type === 'File')),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
    );
const listFiles = (fs: FileSystem.FileSystem, path: Path.Path, folder: string, pattern: string) =>
    fs.glob(pattern, { root: folder }).pipe(
        Effect.flatMap((names) => Effect.forEach(names.toSorted(COLLATOR.compare), (name) => readStamp(fs, path.join(folder, name)), { concurrency: 'unbounded' })),
        Effect.map(Array.getSomes),
    );
const spawnScript = Effect.fnUntraced(function* <E>(processes: ChildProcessSpawner.ChildProcessSpawner['Service'], { binary, variables }: HostShell, probed: Effect.Effect<{ readonly source: Option.Option<string> }, E>, cwd: string, script: Script) {
    const { stmts } = script.tree.syntax;
    const stmt = yield* Effect.fromOption(
        Option.liftPredicate(stmts, Predicate.isTupleOf(1)).pipe(
            Option.map(([first]) => first),
            Option.filter((first) => !first.background && !first.negated && first.cmd?.type === 'CallExpr' && Array.isReadonlyArrayEmpty(first.cmd.assigns) && Array.isReadonlyArrayNonEmpty(first.cmd.args)),
        ),
        () => PlatformError.badArgument({ module: 'Bash', method: 'exec', description: 'unsupported list, pipeline, assignment, or compound command' }),
    );
    const { source } = yield* probed;
    const prelude = yield* Option.match(source, { onNone: () => Effect.succeed(Array.empty<string>()), onSome: (file) => CommandLine.join(['.', file]).pipe(Effect.fromResult, Effect.map(Array.of)) });
    const text = [...prelude, `exec -- ${script.source.slice(script.tree.start(stmt))}`].join('\n');
    const child = yield* processes.spawn(ChildProcess.make(binary, ['-c', script.isRedacted ? Redacted.make(text) : text], { cwd, env: variables, extendEnv: false, stdin: 'ignore' }));
    return yield* child.pid > 0 ? Effect.succeed(child) : child.kill({ killSignal: 'SIGKILL' }).pipe(Effect.ignore, Effect.andThen(PlatformError.systemError({ _tag: 'Unknown', module: 'Bash', method: 'exec', pathOrDescriptor: binary, description: 'missing child process id' })));
});
const openShell = Effect.fnUntraced(function* <D, E>(engine: Engine['Service'], processes: ChildProcessSpawner.ChildProcessSpawner['Service'], host: HostShell, probed: Effect.Effect<{ readonly source: Option.Option<string>; readonly dialect: D }, E>, agent: Option.Option<string>) {
    const cwd = yield* Option.match(agent, {
        onNone: () => engine.cwd,
        onSome: (id) => Effect.flatMap(engine.agents, (agents) => Option.match(Record.get(agents, id), { onNone: () => engine.cwd, onSome: (info) => Effect.succeed(info.cwd) })),
    });
    return {
        environment: Effect.map(probed, ({ dialect }) => ({ dialect, cwd })),
        path: Path.make({
            ...host.path,
            resolve: (...segments) => host.path.resolve(cwd, ...segments),
            relative: (from, to) => host.path.relative(host.path.resolve(cwd, from), host.path.resolve(cwd, to)),
            toFileUrl: (file) => host.path.toFileUrl(host.path.isAbsolute(file) ? file : host.path.join(cwd, file)),
        }),
        exec: (script: Script) => spawnScript(processes, host, probed, cwd, script),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Bash };
