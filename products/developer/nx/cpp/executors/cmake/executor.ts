import { join } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Traversal } from '@rasm/nx/traversal';
import { ProcessError } from '@rasm/process/errors';
import { runProcess } from '@rasm/process/run';
import { Array, Cause, Deferred, Effect, Equal, Exit, FileSystem, Function, Option, Result, Schema, Stream, String, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { CMakeTree } from '#/cmake-tree';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const cmakeExecutor = executor.batch(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        steps: Schema.Array(CMakeTree.PresetStep).check(Schema.isMinLength(1)).annotate({ description: 'Configure presets (and optional cmake --build arguments) run for this target' }),
        commands: Schema.NonEmptyArray(Schema.String).pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Argument lists run in order after each preset configure and optional build' }),
        outputs: executor.outputs,
    }).annotate({ description: 'Configures CMake presets, builds the targets of batched projects sharing a tree, preset, and arguments in one cmake --build, applies the clang-tidy fixes a built preset exports, and runs follow-up commands' }),
    (tasks, { root, taskGraph }) => {
        const byId = new Map(tasks.map((task) => [task.id, task] as const));
        const required = Function.memoize((task: (typeof tasks)[number]) => new Set((taskGraph?.dependencies[task.id] ?? []).flatMap(({ id }) => Array.fromNullishOr(byId.get(id)))));
        const steps = Traversal(
            tasks,
            tasks.flatMap((task) => Array.fromIterable(required(task)).map((dependency) => [dependency, task] as const)),
        )
            .topo()
            .flatMap((task) => task.options.steps.filter(({ targets }) => targets?.length !== 0).map((step) => ({ task, step, commands: task.options.commands ?? [], exit: Deferred.makeUnsafe<Exit.Exit<string, Error | readonly Error[]>>() })));
        const byTask = Map.groupBy(steps, Struct.get('task'));
        const shared = Function.memoize(({ task: { options, launch }, step, commands }: (typeof steps)[number]) => [options.tree, Struct.pick(step, ['configure', 'build']), options.__unparsed__, launch.channels, commands.length > 0]);
        const groups = Array.reduce(steps, Array.empty<Array.NonEmptyArray<(typeof steps)[number]>>(), (grouped, unit) => {
            const after = grouped.findLastIndex((group) => group.some(({ task }) => required(unit.task).has(task)));
            const first = unit.step.build === undefined || unit.commands.length > 0 ? after + 1 : after;
            const groupIndex = grouped.findIndex((group, index) => index >= first && Equal.equals(shared(Array.headNonEmpty(group)), shared(unit)));
            return Option.getOrElse(Array.modify(grouped, groupIndex, Array.append(unit)), () => [...grouped, Array.of(unit)]);
        });
        const settle = ({ exit }: (typeof steps)[number], ended: Exit.Exit<string, Error | readonly Error[]>) => Deferred.succeed(exit, ended);
        const perform = Effect.fnUntraced(function* (group: Array.NonEmptyReadonlyArray<(typeof steps)[number]>, { configure, build }: (typeof steps)[number]['step'], { tree, __unparsed__: words }: (typeof tasks)[number]['options']) {
            const fs = yield* FileSystem.FileSystem;
            const configured = yield* new CMakeTree({ workspaceRoot: root, tree }).open(configure, build);
            const [members, absent] = Array.separate(
                yield* Effect.forEach(group, (unit) =>
                    configured.member(unit.task.project, unit.step).pipe(
                        Effect.map((member) => Result.succeed({ ...unit, ...member, later: unit.commands.length > 0 || member.fixesDirs.length > 0 })),
                        Effect.catchReason('NxError', 'Unsupported', (_, error) => Effect.succeed(Result.fail({ ...unit, error }))),
                    ),
                ),
            );
            yield* Effect.forEach(absent, (unit) => settle(unit, Exit.fail(unit.error)), { discard: true });
            const compiling = members.filter(({ units }) => build !== undefined && units.length > 0);
            const compiled = compiling.length === 0 ? [] : yield* configured.build(build ?? [], compiling, members.some(Struct.get('later')) ? [] : words, (member, ended) => (member.later ? Effect.void : settle(member, ended)));
            const outcomes = new Map(compiled.map(({ member, exit }) => [member, exit] as const));
            yield* Effect.forEach(
                members.filter(({ exit }) => !Deferred.isDoneUnsafe(exit)),
                (member) => {
                    const { task, commands, fixesDirs } = member;
                    const invoke = ([program, ...args]: (typeof commands)[number], index: number) => Effect.map(runProcess([program, ...args, ...(index < commands.length - 1 ? [] : words)], configured.commandOptions), ({ stdout, stderr }) => stdout + stderr);
                    const applied = Effect.filter(fixesDirs, (dir) => fs.exists(dir)).pipe(
                        Effect.flatMap((dirs) => Effect.forEach(dirs, (dir) => runProcess(['clang-apply-replacements', '--format', '--style=file', dir, ...(commands.length > 0 ? [] : words)], { ...configured.commandOptions, cwd: join(root, task.project.data.root) }))),
                        Effect.map(Array.map(({ stdout, stderr }) => stdout + stderr)),
                    );
                    return (outcomes.get(member) ?? Exit.succeed('')).pipe(
                        Effect.flatMap((diagnostics) => Effect.map(applied, Array.prepend(diagnostics))),
                        Effect.flatMap((diagnostics) => (task.launch.channels === undefined ? Effect.forEach(commands, invoke).pipe(Effect.mapError(Array.of)) : Effect.validate(commands, invoke)).pipe(Effect.map((outputs) => [...diagnostics, ...outputs].join('')))),
                        Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, task.launch.spawner),
                        Effect.exit,
                        Effect.flatMap((ended) => settle(member, ended)),
                    );
                },
                { discard: true },
            );
        }, Effect.scoped);
        const performed = Effect.reduce(
            groups,
            () => new Set<(typeof tasks)[number]>(),
            Effect.fnUntraced(function* (failed, group) {
                const [runnable, blocked] = Array.partition(group, (unit) => (required(unit.task).isDisjointFrom(failed) ? Result.succeed(unit) : Result.fail(unit)));
                yield* Effect.forEach(blocked, (unit) => settle(unit, Exit.interrupt()), { discard: true });
                yield* Array.match(runnable, {
                    onEmpty: () => Effect.void,
                    onNonEmpty: (units) => {
                        const { task, step, commands } = Array.headNonEmpty(units);
                        const configuring = new CMakeTree({ workspaceRoot: root, tree: task.options.tree }).configure(step.configure, task.options.__unparsed__).pipe(
                            Effect.flatMap(({ presets, folder, commandOptions }) => (presets.tidy(step.configure).length === 0 ? Effect.void : runProcess(['cmake', '--build', folder, '--target', 'codegen'], commandOptions))),
                            Effect.andThen(Effect.forEach(units, (unit) => settle(unit, Exit.succeed('')), { discard: true })),
                            Effect.scoped,
                        );
                        return (step.build === undefined && commands.length === 0 ? configuring : perform(units, step, task.options)).pipe(
                            Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, task.launch.spawner),
                            Effect.catch((error) => Effect.forEach(units, (unit) => settle(unit, Exit.fail(error)), { discard: true })),
                        );
                    },
                });
                const rejected = yield* Effect.filter(group, ({ exit }) => Effect.map(Deferred.await(exit), Exit.isFailure));
                return failed.union(new Set(rejected.map(Struct.get('task'))));
            }),
        );
        return Stream.fromIterable(tasks).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (task) {
                    const exits = yield* Effect.forEach(byTask.get(task) ?? [], ({ exit }) => Deferred.await(exit));
                    const causes = exits.filter(Exit.isFailure).map(Struct.get('cause'));
                    const failures = causes.filter((cause) => !Cause.hasInterruptsOnly(cause)).flatMap(({ reasons }) => reasons.flatMap((reason) => (Cause.isFailReason(reason) ? Array.ensure(reason.error) : Cause.prettyErrors(Cause.fromReasons([reason])))));
                    const messages = failures.flatMap((error) => (Schema.is(ProcessError)(error) && String.isNonEmpty(error.stderr) && String.isNonEmpty(error.stdout) ? [error.stdout, error.message] : [error.message]));
                    const terminalOutput = [...exits.filter(Exit.isSuccess).map(Struct.get('value')), ...messages].filter(String.isNonEmpty).join('\n');
                    const absent = causes.length > 0 && failures.every((error) => Schema.is(NxError)(error) && error.reason._tag === 'Unsupported');
                    return { task: task.id, result: absent ? { success: false, status: 'skipped' as const, terminalOutput } : { success: causes.length === 0, terminalOutput } };
                }),
                { concurrency: 'unbounded', unordered: true },
            ),
            Stream.mergeEffect(performed),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { cmakeExecutor };
