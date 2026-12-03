import { hash } from 'node:crypto';
import { dirname, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, findAllProjectNodeDependencies } from '@nx/devkit/internal';
import { batchExecutor, UnparsedArguments } from '@rasm/nx/runtime';
import { Array, Clock, Console, Effect, Equal, Match, Option, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { ChildProcess, CommandLine } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeOption(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown)));

const read = Match.type<unknown>().pipe(
    Match.when(Schema.is(Schema.Struct({ reason: Schema.Literal('compiler-message'), manifest_path: Schema.String, message: Schema.Struct({ level: Schema.String, rendered: Schema.NullOr(Schema.String) }) })), ({ manifest_path, message: { level, rendered } }) => ({
        owner: dirname(manifest_path),
        failed: level.startsWith('error'),
        said: Array.fromNullishOr(rendered),
    })),
    Match.when(Schema.is(Schema.Struct({ reason: Schema.Literal('compiler-artifact'), manifest_path: Schema.String, target: Schema.Struct({ kind: Schema.Array(Schema.String) }) })), ({ manifest_path, target: { kind } }) => ({ owner: dirname(manifest_path), built: !kind.includes('custom-build') })),
    Match.when(Schema.is(Schema.Struct({ reason: Schema.Literal('build-finished'), success: Schema.Literal(false) })), () => ({ halted: true })),
    Match.when(Schema.is(Schema.Struct({ type: Schema.Literal('suite'), event: Schema.Literals(['ok', 'failed']), nextest: Schema.Struct({ crate: Schema.String }) })), ({ event, nextest: { crate } }) => ({ owner: crate, tested: true, failed: event === 'failed' })),
    Match.when(Schema.is(Schema.Struct({ type: Schema.Literal('test'), event: Schema.Literal('failed'), name: Schema.String, stdout: Schema.optionalKey(Schema.String) })), ({ name, stdout }) => ({ owner: Array.headNonEmpty(String.split(name, '::')), failed: true, said: [`${name}\n${stdout ?? ''}`] })),
    Match.orElse(() => ({})),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = batchExecutor(
    Schema.Struct({
        cwd: Schema.String.annotate({ description: 'Cargo workspace root, relative to the Nx workspace root' }),
        commands: Schema.NonEmptyArray(
            Schema.Struct({
                args: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Subcommand and its arguments, led by the +toolchain of a workspace a rustup toolchain file pins, a JSON message format among them where each task is decided from the messages of its own package' }),
                trailing: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Arguments after the selected packages, led by the -- ending the arguments of the subcommand' }),
                env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)).annotate({ description: "Environment variables the command runs with, over the caller's" }),
            }),
        ).annotate({ description: 'Cargo invocations in order, a task stopping at its first failure' }),
        packages: Schema.Record(Schema.String, Schema.String)
            .annotate({ description: 'Folder of each package the task selects, relative to the Nx workspace root, by package name, passed to cargo as package ID specs' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        process: Schema.optionalKey(Schema.String).annotate({ description: 'Name of the cargo process the task runs in, tasks of a batch naming one or none sharing theirs, stated where cargo unifies features over the packages one process selects' }),
        suites: Schema.Boolean.annotate({ description: 'Decides the task by the libtest-json-plus suite events of its package in place of compiler artifacts, failing a package a passing run reports no suite of' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        __unparsed__: UnparsedArguments,
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: "Paths the commands write, which the target's outputs name through {options.outputs.<n>}" }),
    }).annotate({
        title: 'Cargo',
        description: 'Runs cargo commands from a workspace root, one process per command for every selected package, each task decided by the compiler messages or nextest suites of its own package, or by the exit status where the command prints neither',
    }),
    (tasks, { root, projectGraph }) =>
        Stream.paginate(
            tasks.map(({ id, project, options }) => ({ ...options, id, project: project.name, at: resolve(root, project.data.root), said: Array.empty<string>(), startTime: Number.POSITIVE_INFINITY })),
            Effect.fnUntraced(function* (planned) {
                const clock = yield* Clock.Clock;
                const { cwd, process, commands, __unparsed__: words } = yield* Effect.fromOption(Array.head(planned));
                const command = Array.headNonEmpty(commands);
                const [group, others] = Array.partition(planned, (task) => (Equal.equals([task.cwd, task.process, task.commands[0], task.__unparsed__], [cwd, process, command, words]) ? Result.succeed(task) : Result.fail(task)));
                const folders = Record.map(Record.fromEntries(group.flatMap(({ packages }) => Record.toEntries(packages))), (at) => resolve(root, at));
                const modules = Record.map(yield* Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph)), (files) => files.map(Struct.get('file')).filter(String.endsWith('.rs')).toSorted());
                const startTime = clock.currentTimeMillisUnsafe();
                const handle = yield* ChildProcess.make('cargo', [...command.args, ...Record.collect(folders, (name, at) => `--package=${pathToFileURL(at).href}#${name}`), ...(command.trailing ?? []), ...words], {
                    cwd: resolve(root, cwd),
                    env: { ...Record.mapEntries(Record.filter(modules, Array.isReadonlyArrayNonEmpty), (files, project) => [`RASM_MODULE_FILES_${project}`, hash('sha256', files.join('\n'))]), ...command.env },
                    extendEnv: true,
                    detached: false,
                    stdin: 'inherit',
                    stderr: 'inherit',
                });
                const [lines, code] = yield* handle.stdout.pipe(
                    Stream.decodeText,
                    Stream.splitLines,
                    Stream.map((line) => ({ line, at: clock.currentTimeMillisUnsafe(), message: Option.getOrUndefined(decode(line)) })),
                    Stream.tap(({ line, message }) => (message === undefined ? Console.log(line) : Effect.void)),
                    Stream.runCollect,
                    Effect.zip(handle.exitCode, { concurrent: true }),
                );
                const ended = clock.currentTimeMillisUnsafe();
                const events = lines.map(({ at, message }) => ({ at, owner: '', failed: false, built: false, halted: false, tested: false, said: Array.empty<string>(), ...read(message) }));
                const owned = Array.groupBy(events, ({ owner }) => folders[owner] ?? owner);
                const foreign = Array.difference(Record.keys(owned), group.map(Struct.get('at'))).flatMap((at) => owned[at] ?? []);
                yield* Effect.forEach(Array.dedupe(foreign.flatMap(Struct.get('said'))), (text) => Console.log(text), { discard: true });
                const failing = new Set(events.filter(Struct.get('failed')).map(Struct.get('owner')));
                const broken = new Set(Record.keys(Record.filter(projectGraph.nodes, ({ data }) => failing.has(resolve(root, data.root)))));
                const results = group.map((task) => {
                    const own = owned[task.at] ?? [];
                    const proven = task.suites ? own.some(Struct.get('tested')) : code === 0 || (events.some(Struct.get('halted')) && own.some(Struct.get('built')));
                    const empty = code === 0 && !proven;
                    return {
                        ...task,
                        failed: empty || own.some(Struct.get('failed')),
                        passed: proven && broken.isDisjointFrom(new Set(findAllProjectNodeDependencies(task.project, projectGraph))),
                        said: Array.dedupe([...task.said, ...own.flatMap(Struct.get('said')), ...(empty ? [`${task.project}: no tests to run\n`] : [])]),
                        startTime: Math.min(task.startTime, startTime),
                        endTime: own.at(-1)?.at ?? ended,
                    };
                });
                const attributed = results.some(Struct.get('failed'));
                const [left, settled] = Array.partition(results, ({ failed, passed, endTime, ...task }) => {
                    const [success, next] = [passed && !failed, Array.tailNonEmpty(task.commands)];
                    const said = failed || passed ? task.said : [...task.said, `${CommandLine.display(['cargo', ...command.args])} exited ${code}\n`];
                    const result = attributed && !failed && !passed ? { success, status: 'skipped' as const, terminalOutput: '' } : { success, terminalOutput: said.join(''), startTime: task.startTime, endTime };
                    return success && Array.isReadonlyArrayNonEmpty(next) ? Result.succeed({ ...task, commands: next }) : Result.fail<BatchExecutorTaskResult>({ task: task.id, result });
                });
                return [settled, Option.liftPredicate([...others, ...left], Array.isReadonlyArrayNonEmpty)] as const;
            }, Effect.scoped),
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
