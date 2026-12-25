import { run } from '@rasm/process/child/run';
import { Shell } from '@rasm/shell/shell';
import type { Script } from '@rasm/shell/syntax/script';
import { Tree } from '@rasm/shell/syntax/tree';
import { Array, Cache, Config, Context, Duration, Effect, Exit, FileSystem, Filter, Glob, Layer, Option, Order, Path, PlatformError, Predicate, Record, Redacted, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import 'sh-syntax/vendors/wasm_exec';
import { getProcessor } from 'sh-syntax/sync';
import { ModError } from '#/errors';
import { ModLayout } from '#/plugin/layout';
import { Engine } from '#/session/engine';
import { ToolCalls } from '#/session/tool-calls';

// --- [VALUES] --------------------------------------------------------------------------

const COLLATOR = new Intl.Collator(undefined, { numeric: true });

// --- [COMPOSITION] ---------------------------------------------------------------------

const parser = Layer.unwrap(
    Effect.gen(function* () {
        const [engine, fs, path] = yield* Effect.all([Engine, FileSystem.FileSystem, Path.Path]);
        const module = yield* Effect.flatMap(fs.readFile(path.join(engine.plugin.root, ModLayout.parser)), engine.wasm.compile);
        return Shell.layer({ processor: getProcessor(module) });
    }),
);

// --- [TYPES] ---------------------------------------------------------------------------

class Bash extends Context.Service<Bash>()('@rasm/claude-mods/session/bash', {
    make: Effect.gen(function* () {
        const [engine, fs, processes, path, random] = yield* Effect.all([Engine, FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner, Path.Path, SecureRandom.SecureRandom]);
        const [{ stdout }, plugin, sessionId, shell] = yield* Effect.all([run(['env', '-0'], { extendEnv: false }), Config.all({ data: Config.String('CLAUDE_PLUGIN_DATA'), pid: Config.String('CLAUDE_PID') }), engine.session.id, Shell], { concurrency: 'unbounded' });
        const variables = Record.fromEntries(
            Array.filterMap(
                stdout.split('\0'),
                Filter.fromPredicateOption((entry) =>
                    String.indexOf('=')(entry).pipe(
                        Option.filter((at) => at > 0),
                        Option.map((at) => [entry.slice(0, at), entry.slice(at + 1)] as const),
                    ),
                ),
            ),
        );
        const readVariable = (name: string) => Option.filter(Record.get(variables, name), String.isNonEmpty);
        const binaryOption = Option.orElse(readVariable('CLAUDE_CODE_SHELL'), () => readVariable('SHELL'));
        const homeOption = Option.orElse(readVariable('CLAUDE_CONFIG_DIR'), () => Option.map(readVariable('HOME'), (folder) => path.join(folder, '.claude')));
        const missing = [...(Option.isNone(binaryOption) ? ['SHELL'] : []), ...(Option.isNone(homeOption) ? ['HOME'] : [])];
        const { binary, home } = yield* Effect.fromOption(Option.all({ binary: binaryOption, home: homeOption }), () => ModError.of({ _tag: 'Unconfigured', ...(Array.isReadonlyArrayNonEmpty(missing) && { missing }) }, 'bash environment'));
        const dialects = path.join(plugin.data, 'dialect', `${plugin.pid}-${sessionId}`, yield* random.uuidV7());
        yield* Effect.addFinalizer(() => Effect.ignore(fs.remove(dialects, { recursive: true, force: true })));
        const probes = yield* Cache.makeWith(
            (sources: readonly { readonly file: string; readonly mtime: Option.Option<Date> }[]) =>
                Array.match(sources, {
                    onEmpty: () => Effect.map(shell.dialect({ shell: binary, environment: variables }), (dialect) => ({ source: Option.none<string>(), dialect })),
                    onNonEmpty: Effect.fnUntraced(function* (entries) {
                        const text = (yield* Effect.forEach(entries, ({ file }) => Effect.fromResult(CommandLine.join(['.', file])))).join('\n');
                        const source = path.join(dialects, `${yield* random.uuidV7()}.sh`);
                        yield* fs.writeFileString(source, text);
                        return { source: Option.some(source), dialect: yield* shell.dialect({ shell: binary, environment: variables, source }) };
                    }),
                }),
            { capacity: 1, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) },
        );
        const readStamp = (file: string) =>
            fs.stat(file).pipe(
                Effect.map(({ type, mtime }) => (type === 'File' ? Option.some({ file, mtime }) : Option.none())),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
            );
        const listFiles = (folder: string, pattern: string) =>
            fs.glob(pattern, { root: folder }).pipe(
                Effect.flatMap((names) => Effect.forEach(names.toSorted(COLLATOR.compare), (name) => readStamp(path.join(folder, name)), { concurrency: 'unbounded' })),
                Effect.map(Array.getSomes),
            );
        const probed = Effect.gen(function* () {
            const [snapshots, launched, hooks] = yield* Effect.all(
                [listFiles(path.join(home, 'shell-snapshots'), `snapshot-${Glob.escape(path.basename(binary))}-*`), Option.match(readVariable('CLAUDE_ENV_FILE'), { onNone: () => Effect.succeedNone, onSome: readStamp }), listFiles(path.join(home, 'session-env', sessionId), '*-hook-[0-9]*.sh')],
                { concurrency: 'unbounded' },
            );
            return yield* Cache.get(probes, [...(Array.isReadonlyArrayNonEmpty(snapshots) ? [Array.max(snapshots, BY_MTIME)] : []), ...Option.toArray(launched), ...hooks]);
        });
        const shellOf = Effect.fnUntraced(function* (agentId?: string) {
            const agents = agentId === undefined ? {} : yield* engine.agent.list;
            const cwd = agents[agentId ?? '']?.cwd ?? (yield* engine.session.cwd);
            const environment = Effect.map(probed, ({ dialect }) => ({ dialect, cwd }));
            const command = Effect.fnUntraced(function* (script: Script) {
                const { stmts } = script.tree.syntax;
                const stmt = yield* Effect.fromOption(
                    Option.liftPredicate(stmts, Predicate.isTupleOf(1)).pipe(
                        Option.map(([first]) => first),
                        Option.filter((first) => !Tree.isAsynchronous(first) && !first.negated && first.cmd?.type === 'CallExpr' && Array.isReadonlyArrayEmpty(first.cmd.assigns) && Array.isReadonlyArrayNonEmpty(first.cmd.args)),
                    ),
                    () => PlatformError.badArgument({ module: 'Bash', method: 'command', description: 'one simple command is taken, with no list, pipeline, &, negation, leading assignment or compound statement' }),
                );
                const { source } = yield* probed;
                const prelude = yield* Option.match(source, { onNone: () => Effect.succeed(Array.empty<string>()), onSome: (file) => CommandLine.join(['.', file]).pipe(Effect.fromResult, Effect.map(Array.of)) });
                const text = [...prelude, `exec ${script.source.slice(script.tree.start(stmt))}`].join('\n');
                return ChildProcess.make(binary, ['-c', script.isRedacted ? Redacted.make(text) : text], { cwd, env: variables, extendEnv: false, stdin: 'ignore' });
            });
            return {
                environment,
                parse: (source: string) => Effect.flatMap(environment, (at) => shell.parse(source, at)),
                path: Path.make({ ...path, resolve: (...segments) => path.resolve(cwd, ...segments), relative: (from, to) => path.relative(path.resolve(cwd, from), path.resolve(cwd, to)), toFileUrl: (file) => path.toFileUrl(path.isAbsolute(file) ? file : path.join(cwd, file)) }),
                command,
                exec: Effect.fnUntraced(function* (script: Script) {
                    const child = yield* processes.spawn(yield* command(script));
                    return yield* child.pid > 0 ? Effect.succeed(child) : child.kill({ killSignal: 'SIGKILL' }).pipe(Effect.ignore, Effect.andThen(PlatformError.systemError({ _tag: 'Unknown', module: 'Bash', method: 'exec', pathOrDescriptor: binary, description: 'missing child process id' })));
                }),
            };
        });
        const texts = (words: readonly { readonly text: Option.Option<string> }[]) => Array.getSomes(words.map(({ text }) => text));
        return {
            shell: shellOf,
            effects: Effect.fnUntraced(function* (command: string, agentId?: string) {
                const invocations = yield* Effect.flatMap(
                    Effect.flatMap(shellOf(agentId), ({ parse }) => parse(command)),
                    (script) => script.invocations,
                );
                const leaves = invocations.flatMap((invocation) => invocation.leaves);
                return {
                    programs: leaves.flatMap(({ name, path: found, arguments: { operands }, cwd }) => Option.toArray(Option.map(name, (program) => ({ program, path: found, operands: texts(operands.map(({ word }) => word)), cwd })))),
                    changes: leaves.flatMap(({ writes, deletes }) => [...texts(writes).map((file) => ({ path: file, removed: false })), ...texts(deletes).map((file) => ({ path: file, removed: true }))]),
                };
            }),
        };
    }),
}) {
    static readonly layerNoDeps = Layer.effect(
        ToolCalls.Commands,
        Bash.useSync(
            ({ effects }) =>
                (command, agentId) =>
                    Effect.catchCause(effects(command, agentId), (cause) => Effect.as(Effect.logWarning('command unread', cause), { programs: [], changes: [] })),
        ),
    ).pipe(Layer.provideMerge(Layer.effect(this, this.make)));
    static readonly layer = this.layerNoDeps.pipe(Layer.provide(parser));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const BY_MTIME = Order.Struct({ mtime: Option.makeOrder(Order.Date) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Bash };
