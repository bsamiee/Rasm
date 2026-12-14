import { hash } from 'node:crypto';
import { dirname, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import { type BatchExecutorTaskResult, findAllProjectNodeDependencies } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Clock, Console, Effect, Equal, Match, Option, Order, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { ChildProcess, CommandLine } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMessage = Schema.decodeOption(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown)));

const classifyEvent = Match.type<unknown>().pipe(
    Match.when(Schema.is(Schema.Struct({ reason: Schema.Literal('compiler-message'), manifest_path: Schema.String, message: Schema.Struct({ level: Schema.String, rendered: Schema.NullOr(Schema.String) }) })), ({ manifest_path, message: { level, rendered } }) => ({
        owner: dirname(manifest_path),
        failed: level.startsWith('error'),
        compileFailed: level.startsWith('error'),
        linted: level === 'warning',
        said: Array.fromNullishOr(rendered),
    })),
    Match.when(Schema.is(Schema.Struct({ reason: Schema.Literal('compiler-artifact'), manifest_path: Schema.String, target: Schema.Struct({ kind: Schema.Array(Schema.String) }) })), ({ manifest_path, target: { kind } }) => ({
        owner: dirname(manifest_path),
        built: !kind.includes('custom-build'),
    })),
    Match.when(Schema.is(Schema.Struct({ reason: Schema.Literal('build-finished'), success: Schema.Literal(false) })), () => ({ halted: true })),
    Match.when(Schema.is(Schema.Struct({ type: Schema.Literal('suite'), event: Schema.Literals(['ok', 'failed']), nextest: Schema.Struct({ crate: Schema.String }) })), ({ event, nextest: { crate } }) => ({
        owner: crate,
        tested: true,
        failed: event === 'failed',
    })),
    Match.when(Schema.is(Schema.Struct({ type: Schema.Literal('test'), event: Schema.Literal('failed'), name: Schema.String, stdout: Schema.optionalKey(Schema.String) })), ({ name, stdout }) => ({
        owner: Array.headNonEmpty(String.split(name, '::')),
        failed: true,
        said: [`${name}\n${stdout ?? ''}`],
    })),
    Match.orElse(() => ({})),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const runCargo = executor.batch(
    Schema.Struct({
        cwd: Schema.String.annotate({ description: 'Cargo workspace root, relative to the Nx workspace root' }),
        commands: Schema.NonEmptyArray(
            Schema.Struct({
                args: Schema.NonEmptyArray(Schema.String),
                passthroughArgs: Schema.String.pipe(Schema.Array, Schema.optionalKey),
                env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
                expectTestSuites: Schema.optionalKey(Schema.Boolean),
            }),
        ).annotate({
            description: 'Runs Cargo commands in order, placing --package flags between args and passthroughArgs. Read-only checks with --keep-going collect diagnostics across commands',
        }),
        packages: Schema.Record(Schema.String, Schema.String)
            .annotate({ description: 'Folder of each selected package by name, relative to the Nx workspace root' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        batchGroup: Schema.optionalKey(Schema.String).annotate({ description: 'Batched tasks with different group keys run in separate Cargo processes, preventing unintended feature unification' }),
        featureDigest: Schema.optionalKey(Schema.String).annotate({ description: 'SHA digest of the workspace-unified dependency features affecting this crate' }),
        moduleFilesEnvPrefixes: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Environment variable prefixes, one per lint library, under each of which every project receives a SHA-256 digest of its sorted .rs files' }),
        warnings: Schema.optionalKey(Schema.Literals(['warn', 'allow', 'deny'])).annotate({ description: 'Cargo build.warnings policy in effect, where deny fails each crate a lint warning names' }),
        outputs: executor.outputs,
    }).annotate({
        description: 'Runs Cargo commands, batching tasks with matching invocations into one process and attributing compiler and nextest events per crate',
    }),
    (tasks, { root, projectGraph }) =>
        Effect.tryPromise({
            try: () => createProjectFileMapUsingProjectGraph(projectGraph),
            catch: (cause) => new Cause.UnknownError(cause, 'Failed to read project file map for module digests'),
        }).pipe(
            Effect.map((fileMap) =>
                Record.filter(
                    Record.map(fileMap, (files) => files.map(Struct.get('file')).filter(String.endsWith('.rs')).toSorted()),
                    Array.isReadonlyArrayNonEmpty,
                ),
            ),
            Effect.cached,
            Effect.map((rustFiles) =>
                Stream.paginate(
                    tasks.map(({ id, project, options }) => ({ ...options, id, project: project.name, at: resolve(root, project.data.root), rejected: false, said: Array.empty<string>(), startTime: Number.POSITIVE_INFINITY })),
                    Effect.fnUntraced(function* (planned) {
                        const clock = yield* Clock.Clock;
                        const first = planned.reduce(Order.max(Order.mapInput(Order.Number, (task) => task.commands.length)), yield* Effect.fromOption(Array.head(planned)));
                        const { cwd, batchGroup, moduleFilesEnvPrefixes, commands, __unparsed__ } = first;
                        const command = Array.headNonEmpty(commands);
                        const [group, others] = Array.partition(planned, (task) =>
                            (command.args[0] === 'test' ? task === first : Equal.equals([task.cwd, task.batchGroup, task.moduleFilesEnvPrefixes, task.commands[0], task.__unparsed__], [cwd, batchGroup, moduleFilesEnvPrefixes, command, __unparsed__])) ? Result.succeed(task) : Result.fail(task),
                        );
                        const folders = Record.map(Record.fromEntries(group.flatMap(({ packages }) => Record.toEntries(packages))), (folder) => resolve(root, folder));
                        const startTime = clock.currentTimeMillisUnsafe();
                        const injectModuleFiles = command.args[0] === 'dylint' && moduleFilesEnvPrefixes !== undefined;
                        const handle = yield* ChildProcess.make(
                            'cargo',
                            [...command.args, ...Record.collect(folders, (name, folder) => `--package=${command.args[0] === 'insta' ? name : `${pathToFileURL(folder).href}#${name}`}`), ...Array.match(command.passthroughArgs ?? [], { onEmpty: Array.empty<string>, onNonEmpty: Array.prepend('--') }), ...__unparsed__],
                            {
                                cwd: resolve(root, cwd),
                                env: { ...(injectModuleFiles && Record.fromEntries(Array.cartesianWith(moduleFilesEnvPrefixes, Record.toEntries(yield* rustFiles), (prefix, [project, files]) => [`${prefix}${project}`, hash('sha256', files.join('\n'))] as const))), ...command.env },
                                extendEnv: true,
                                detached: false,
                                stdin: 'inherit',
                                stderr: 'inherit',
                            },
                        );
                        const [lines, code] = yield* handle.stdout.pipe(
                            Stream.decodeText,
                            Stream.splitLines,
                            Stream.map((line) => ({ line, at: clock.currentTimeMillisUnsafe(), message: Option.getOrUndefined(decodeMessage(line)) })),
                            Stream.tap(({ line, message }) => (message === undefined ? Console.log(line) : Effect.void)),
                            Stream.runCollect,
                            Effect.zip(handle.exitCode, { concurrent: true }),
                        );
                        const ended = clock.currentTimeMillisUnsafe();
                        const events = lines.map(({ at, message }) => ({ at, owner: '', failed: false, compileFailed: false, linted: false, built: false, halted: false, tested: false, said: Array.empty<string>(), ...classifyEvent(message) }));
                        const owned = Array.groupBy(events, ({ owner }) => folders[owner] ?? owner);
                        yield* Effect.forEach(Array.dedupe(Array.difference(Record.keys(owned), group.map(Struct.get('at'))).flatMap((folder) => (owned[folder] ?? []).flatMap(Struct.get('said')))), (line) => Console.log(line), { discard: true });
                        const failing = new Set(events.filter(Struct.get('compileFailed')).map(({ owner }) => folders[owner] ?? owner));
                        const broken = new Set(Record.keys(Record.filter(projectGraph.nodes, ({ data }) => failing.has(resolve(root, data.root)))));
                        const results = group.map((task) => {
                            const own = owned[task.at] ?? [];
                            const proven = command.expectTestSuites === true ? own.some(Struct.get('tested')) : code === 0 || (events.some(Struct.get('halted')) && own.some(Struct.get('built')));
                            const empty = code === 0 && !proven;
                            return {
                                ...task,
                                failed: empty || own.some(({ failed, linted }) => failed || (linted && task.warnings === 'deny')),
                                passed: proven && (broken.size === 0 || broken.isDisjointFrom(new Set(findAllProjectNodeDependencies(task.project, projectGraph)))),
                                said: Array.dedupe([...task.said, ...own.flatMap(Struct.get('said')), ...(empty ? [`${task.project}: no tests to run\n`] : [])]),
                                startTime: Math.min(task.startTime, startTime),
                                endTime: own.at(-1)?.at ?? ended,
                            };
                        });
                        const attributed = results.some(Struct.get('failed'));
                        const keepGoing = !command.args.includes('--fix') && (command.passthroughArgs ?? command.args).includes('--keep-going');
                        const [left, settled] = Array.partition(results, ({ failed, passed, endTime, ...task }) => {
                            const rejected = task.rejected || failed;
                            const success = passed && !rejected;
                            const next = Array.tailNonEmpty(task.commands);
                            return (failed ? keepGoing : passed) && Array.isReadonlyArrayNonEmpty(next)
                                ? Result.succeed({ ...task, rejected, commands: next })
                                : Result.fail<BatchExecutorTaskResult>({
                                      task: task.id,
                                      result:
                                          attributed && !rejected && !passed
                                              ? { success, status: 'skipped', terminalOutput: task.said.join('') }
                                              : { success, terminalOutput: (failed || passed ? task.said : [...task.said, `${CommandLine.display(['cargo', ...command.args])} exited ${code}\n`]).join(''), startTime: task.startTime, endTime },
                                  });
                        });
                        return [settled, Option.liftPredicate([...others, ...left], Array.isReadonlyArrayNonEmpty)] as const;
                    }, Effect.scoped),
                ),
            ),
            Stream.unwrap,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCargo };
