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

const BY_MTIME = Order.Struct({ mtime: Option.makeOrder(Order.Date) });
const COLLATOR = new Intl.Collator(undefined, { numeric: true });
const VARIABLES = /(?<=^|\0)(?<name>[^\0=]+)=(?<value>[^\0]*)/gv;

// --- [TYPES] ---------------------------------------------------------------------------

const Programs = Context.Reference<NonNullable<Parameters<typeof Shell.make>[0]['programs']>>('@rasm/claude-mods/session/bash/Programs', { defaultValue: () => [] });

class Bash extends Context.Service<Bash>()('@rasm/claude-mods/session/bash', {
    make: Effect.gen(function* () {
        const [engine, fs, processes, path, random, programs] = yield* Effect.all([Engine, FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner, Path.Path, SecureRandom.SecureRandom, Programs]);
        const context = yield* Effect.context<ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem>();
        const startups = path.join(yield* Config.String('CLAUDE_PLUGIN_DATA'), 'dialect', yield* random.uuidV7());
        yield* Effect.addFinalizer(() => Effect.ignore(fs.remove(startups, { recursive: true, force: true })));
        const parser = yield* fs.readFile(path.join(engine.plugin.root, wasm)).pipe(
            Effect.flatMap((bytes) => engine.wasm.compile(bytes)),
            Effect.flatMap((module) => Shell.make({ processor: getProcessor(module), programs })),
            Effect.provideContext(context),
            Effect.cachedWithTTL(lasting),
        );
        const settings = yield* Effect.gen(function* () {
            const { stdout } = yield* runProcess(['env', '-0'], { extendEnv: false });
            const variables = Record.fromEntries(stdout.matchAll(VARIABLES).map(([, name = '', value = '']) => [name, value] as const));
            const read = (name: string) => Option.filter(Record.get(variables, name), String.isNonEmpty);
            const binary = Option.orElse(read('CLAUDE_CODE_SHELL'), () => read('SHELL'));
            const home = Option.orElse(read('CLAUDE_CONFIG_DIR'), () => Option.map(read('HOME'), (folder) => path.join(folder, '.claude')));
            const missing = Record.keys(Record.filter({ SHELL: binary, HOME: home }, Option.isNone));
            const paths = yield* Effect.fromOption(Option.all({ binary, home }), () => ModError.of({ _tag: 'Unconfigured', ...(Array.isReadonlyArrayNonEmpty(missing) && { missing }) }, 'bash environment'));
            return { ...paths, variables, launch: read('CLAUDE_ENV_FILE') };
        }).pipe(Effect.provideContext(context), Effect.cachedWithTTL(lasting));

        // --- [STARTUP_FILES]

        const dialectCache = yield* Cache.makeWith(
            Effect.fnUntraced(function* (sources: readonly { readonly file: string; readonly mtime: Option.Option<Date> }[]) {
                const [{ binary, variables }, shell] = yield* Effect.all([settings, parser], { concurrency: 'unbounded' });
                const lines = yield* Effect.forEach(sources, ({ file }) => Effect.fromResult(CommandLine.join(['.', file])));
                const startupFile = yield* random.uuidV7().pipe(
                    Effect.map((id) => path.join(startups, `${id}.sh`)),
                    Effect.tap((file) => fs.writeFileString(file, lines.join('\n'))),
                    Effect.when(Effect.succeed(lines.length > 0)),
                );
                return { startupFile, dialect: yield* shell.probeDialect({ binary, environment: variables, ...Record.getSomes({ startupFile }) }) };
            }),
            { capacity: 1, timeToLive: lasting },
        );
        const statFile = (file: string) =>
            fs.stat(file).pipe(
                Effect.map(({ type, mtime }) => (type === 'File' ? Option.some({ file, mtime }) : Option.none())),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
            );
        const listFiles = (folder: string, pattern: string) =>
            fs.glob(pattern, { root: folder }).pipe(
                Effect.flatMap((names) => Effect.forEach(names.toSorted(COLLATOR.compare), (name) => statFile(path.join(folder, name)), { concurrency: 'unbounded' })),
                Effect.map(Array.getSomes),
            );
        const readDialect = Effect.gen(function* () {
            const [{ binary, home, launch }, session] = yield* Effect.all([settings, engine.session.id()]);
            const [snapshots, envFile, hooks] = yield* Effect.all([listFiles(path.join(home, 'shell-snapshots'), `snapshot-${Glob.escape(path.basename(binary))}-*`), Option.match(launch, { onNone: () => Effect.succeedNone, onSome: statFile }), listFiles(path.join(home, 'session-env', session), '*-hook-[0-9]*.sh')], {
                concurrency: 'unbounded',
            });
            return yield* Cache.get(dialectCache, [...(Array.isReadonlyArrayNonEmpty(snapshots) ? [Array.max(snapshots, BY_MTIME)] : []), ...Option.toArray(envFile), ...hooks]);
        });

        // --- [COMMANDS]

        const shell = Effect.fnUntraced(function* (agentId?: string) {
            const agents = agentId === undefined ? [] : yield* engine.agent.list();
            const cwd = agents.find(({ id }) => id === agentId)?.cwd ?? (yield* engine.session.cwd());
            const environment = Effect.map(readDialect, ({ dialect }) => ({ dialect, cwd }));
            const command = Effect.fnUntraced(function* (script: Script) {
                const stmt = yield* Effect.fromOption(script.simpleCommand, () => PlatformError.badArgument({ module: 'Bash', method: 'command', description: 'one simple command is taken, with no list, pipeline, &, negation, leading assignment or compound statement' }));
                const [{ binary, variables }, { startupFile }] = yield* Effect.all([settings, readDialect]);
                const prelude = yield* Effect.forEach(Option.toArray(startupFile), (file) => Effect.fromResult(CommandLine.join(['.', file])));
                const text = [...prelude, `exec ${script.source.slice(script.tree.start(stmt))}`].join('\n');
                return ChildProcess.make(binary, ['-c', script.isRedacted ? Redacted.make(text) : text], { cwd, env: variables, extendEnv: false, stdin: 'ignore' });
            });
            return {
                environment,
                parse: (source: string) => Effect.flatMap(Effect.all([parser, environment], { concurrency: 'unbounded' }), ([syntax, parseOptions]) => syntax.parse(source, parseOptions)),
                path: Path.make({ ...path, resolve: (...segments) => path.resolve(cwd, ...segments), relative: (from, to) => path.relative(path.resolve(cwd, from), path.resolve(cwd, to)), toFileUrl: (file) => path.toFileUrl(path.isAbsolute(file) ? file : path.join(cwd, file)) }),
                command,
                exec: Effect.fnUntraced(function* (script: Script) {
                    const childCommand = yield* command(script);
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
    static readonly Programs = Programs;
    static readonly layer = Layer.effect(
        ToolCalls.AnalyzeCommand,
        Bash.useSync(
            ({ analyze }) =>
                (command, agentId) =>
                    Effect.catchCause(analyze(command, agentId), (cause) => Effect.andThen(Effect.logWarning('command unread', cause), ToolCalls.AnalyzeCommand.defaultValue()(command, agentId))),
        ),
    ).pipe(Layer.provideMerge(Layer.effect(this, this.make)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const lasting = <A, E>(exit: Exit.Exit<A, E>): Duration.Input => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Bash };
