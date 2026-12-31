import { runProcess } from '@rasm/process/run';
import { Shell } from '@rasm/shell/shell';
import type { Script } from '@rasm/shell/syntax/script';
import { Array, Cache, Config, Context, Duration, Effect, Exit, FileSystem, Glob, Layer, Option, Order, Path, PlatformError, Record, Redacted, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import 'sh-syntax/vendors/wasm_exec';
import wasm from 'sh-syntax/main.wasm?url';
import { getProcessor } from 'sh-syntax/sync';
import { ModError } from '#/errors';
import { Engine } from '#/session/engine';
import { ToolCalls } from '#/session/tool-calls';

// --- [VALUES] --------------------------------------------------------------------------

const BY_MTIME = Order.Struct({ mtimeMs: Order.Number });
const COLLATOR = new Intl.Collator(undefined, { numeric: true });
const VARIABLES = /(?<=^|\0)(?<name>[^\0=]+)=(?<value>[^\0]*)/gv;

// --- [TYPES] ---------------------------------------------------------------------------

class Bash extends Context.Service<Bash>()('@rasm/claude-mods/session/bash', {
    make: Effect.fnUntraced(function* (options: Pick<Parameters<typeof Shell.make>[0], 'programs'> = {}) {
        const [engine, fs, processes, path, random] = yield* Effect.all([Engine, FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner, Path.Path, SecureRandom.SecureRandom]);
        const context = yield* Effect.context<ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem>();
        const startups = path.join(yield* Config.String('CLAUDE_PLUGIN_DATA'), 'dialect', yield* random.uuidV7());
        yield* Effect.addFinalizer(() => Effect.ignore(fs.remove(startups, { recursive: true, force: true })));

        const settings = yield* Effect.gen(function* () {
            const [{ stdout }, module] = yield* Effect.all([runProcess(['env', '-0'], { extendEnv: false }), Effect.flatMap(fs.readFile(path.join(engine.plugin.root, wasm)), (bytes) => engine.wasm.compile(bytes))], { concurrency: 'unbounded' });
            const variables = Record.fromEntries(stdout.matchAll(VARIABLES).map(([, name = '', value = '']) => [name, value] as const));
            const read = (name: string) => Option.filter(Record.get(variables, name), String.isNonEmpty);
            const binary = Option.orElse(read('CLAUDE_CODE_SHELL'), () => read('SHELL'));
            const home = Option.orElse(read('CLAUDE_CONFIG_DIR'), () => Option.map(read('HOME'), (folder) => path.join(folder, '.claude')));
            const missing = Record.keys(Record.filter({ SHELL: binary, HOME: home }, Option.isNone));
            const paths = yield* Effect.fromOption(Option.all({ binary, home }), () => ModError.of({ _tag: 'Unconfigured', ...(Array.isReadonlyArrayNonEmpty(missing) && { missing }) }, 'bash environment'));
            const parser = yield* Shell.make({ ...options, processor: getProcessor(module) });
            return { ...paths, parser, variables, launch: read('CLAUDE_ENV_FILE') };
        }).pipe(Effect.provideContext(context), Effect.cachedWithTTL(lasting));

        // --- [STARTUP_FILES]

        const statFile = (file: string) =>
            engine.fs.stat(file, { resolve: true }).pipe(
                Effect.map(({ kind, mtimeMs, size, version, realPath }) => (kind === 'file' ? Option.some({ file, mtimeMs, size, version, realPath }) : Option.none())),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
            );

        const listFiles = (folder: string, pattern: string) =>
            fs.glob(pattern, { root: folder }).pipe(
                Effect.flatMap((names) => Effect.forEach(names.toSorted(COLLATOR.compare), (name) => statFile(path.join(folder, name)), { concurrency: 'unbounded' })),
                Effect.map(Array.getSomes),
            );

        const sourceFile = (file: string) => Effect.fromResult(CommandLine.join(['.', file]));
        const launches = new WeakMap<Script['dialect'], { readonly cwd: string; readonly prelude: readonly string[] }>();

        const dialects = yield* Cache.makeWith(
            Effect.fnUntraced(function* ({ cwd, sources }: { readonly cwd: string; readonly sources: Effect.Success<ReturnType<typeof listFiles>> }) {
                const { binary, variables, parser } = yield* settings;
                const lines = yield* Effect.forEach(sources, ({ file }) => sourceFile(file));
                const startupFile = yield* random.uuidV7().pipe(
                    Effect.map((id) => path.join(startups, `${id}.sh`)),
                    Effect.tap((file) => fs.writeFileString(file, lines.join('\n'))),
                    Effect.when(Effect.succeed(lines.length > 0)),
                );
                const dialect = yield* parser.probeDialect({ binary, environment: variables, cwd, ...Record.getSomes({ startupFile }) });
                launches.set(dialect, { cwd, prelude: yield* Effect.forEach(Option.toArray(startupFile), sourceFile) });
                return { dialect, cwd };
            }),
            { capacity: 1, timeToLive: lasting },
        );

        // --- [COMMANDS]

        const shell = Effect.fnUntraced(function* (agentId?: string) {
            const agents = agentId === undefined ? [] : yield* engine.agent.list();
            const cwd = agents.find(({ id }) => id === agentId)?.cwd ?? (yield* engine.session.cwd());
            const { binary, home, launch, parser } = yield* settings;

            const environment = Effect.gen(function* () {
                const sessionHooks = Effect.flatMap(engine.session.id(), (session) => listFiles(path.join(home, 'session-env', session), '*-hook-[0-9]*.sh'));
                const [snapshots, envFile, hooks] = yield* Effect.all([listFiles(path.join(home, 'shell-snapshots'), `snapshot-${Glob.escape(path.basename(binary))}-*`), Option.match(launch, { onNone: () => Effect.succeedNone, onSome: statFile }), sessionHooks], { concurrency: 'unbounded' });
                const sources = [...(Array.isReadonlyArrayNonEmpty(snapshots) ? [Array.max(snapshots, BY_MTIME)] : []), ...Option.toArray(envFile), ...hooks];
                return yield* Cache.get(dialects, { cwd, sources });
            });

            const command = Effect.fnUntraced(function* (original: Script) {
                const { cmd } = yield* Effect.fromOption(original.simpleCommand, () => PlatformError.badArgument({ module: 'Bash', method: 'command', description: 'one simple command is taken, with no list, pipeline, &, negation, leading assignment or compound statement' }));
                const script = yield* original.edit((editor) => [editor.before(cmd.args[0], ['exec'])]);
                const { dialect } = script;
                const selected = launches.get(dialect) ?? { cwd, prelude: [] };
                const text = [...selected.prelude, script.source].join('\n');
                return { script, command: ChildProcess.make(dialect.binary, ['-c', script.isRedacted ? Redacted.make(text) : text], { cwd: selected.cwd, env: dialect.environment, extendEnv: false, stdin: 'ignore' }) };
            });

            return {
                environment,
                parse: (source: string) => Effect.flatMap(environment, (current) => parser.parse(source, current)),
                path: Path.make({ ...path, resolve: (...segments) => path.resolve(cwd, ...segments), relative: (from, to) => path.relative(path.resolve(cwd, from), path.resolve(cwd, to)), toFileUrl: (file) => path.toFileUrl(path.isAbsolute(file) ? file : path.join(cwd, file)) }),
                command,
                exec: Effect.fnUntraced(function* (script: Script) {
                    const childCommand = (yield* command(script)).command;
                    const child = yield* processes.spawn(childCommand);
                    return yield* child.pid > 0 ? Effect.succeed(child) : child.kill({ killSignal: 'SIGKILL' }).pipe(Effect.ignore, Effect.andThen(PlatformError.systemError({ _tag: 'Unknown', module: 'Bash', method: 'exec', pathOrDescriptor: childCommand.command, description: 'missing child process id' })));
                }),
            };
        });

        return {
            shell,
            analyze: Effect.fnUntraced(function* (command: string, agentId?: string) {
                const { parse } = yield* shell(agentId);
                const invocations = yield* Effect.flatMap(parse(command), (script) => script.invocations);
                const localInvocations = invocations.filter(({ host }) => host._tag === 'Local');
                const changes = localInvocations.flatMap(({ writes, deletes }) => [...writes.map(({ text }) => ({ text, removed: false })), ...deletes.map(({ text }) => ({ text, removed: true }))]);
                return {
                    programs: invocations.flatMap(({ name, subcommands, arguments: { operands }, cwd }) => Option.toArray(Option.map(name, (program) => ({ program, path: subcommands, operands: Array.getSomes(operands.map(({ word }) => word.text)), cwd })))),
                    changes: Array.getSomes(changes.map(({ text, removed }) => Option.map(text, (file) => ({ path: file, removed })))),
                    opaque: localInvocations.some(({ opaque }) => opaque) || changes.some(({ text }) => Option.isNone(text)),
                };
            }),
        };
    }),
}) {
    static readonly layer = (options: Parameters<typeof Bash.make>[0] = {}) =>
        Layer.effect(
            ToolCalls.AnalyzeCommand,
            Bash.useSync(
                ({ analyze }) =>
                    (command, agentId) =>
                        Effect.catchCause(analyze(command, agentId), (cause) => Effect.andThen(Effect.logWarning('command unread', cause), ToolCalls.AnalyzeCommand.defaultValue()(command, agentId))),
            ),
        ).pipe(Layer.provideMerge(Layer.effect(this, this.make(options))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const lasting = <A, E>(exit: Exit.Exit<A, E>): Duration.Input => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Bash };
