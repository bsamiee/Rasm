import { join } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Reach } from '@rasm/nx/reach';
import { run } from '@rasm/process/child/run';
import { ExitError } from '@rasm/process/errors';
import { Array, Cause, Console, Deferred, Effect, Equal, Exit, FileSystem, Option, Result, Schema, Stream, String, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { CMakeTree } from '#/cmake-tree';

// --- [VALUES] --------------------------------------------------------------------------

const OUTPUT_LIMIT = 64 * 1024;
const UNBOUNDED = { concurrency: 'unbounded' } as const;
const hasFlag = (tokens: readonly string[], names: readonly string[]) => tokens.some((token) => names.some((flag) => token === flag || token.startsWith(`${flag}=`)));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runCmake = executor.batch(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        presets: Schema.Array(CMakeTree.PresetStep).check(Schema.isMinLength(1)).annotate({ description: 'Configure presets (and optional cmake --build arguments) run for this target' }),
        commands: Schema.NonEmptyArray(Schema.String).pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Argument lists run in order after each preset configure and optional build' }),
        outputs: executor.outputs,
    }).annotate({ description: 'Configures CMake presets, records File API replies, builds the targets of batched projects sharing a tree, preset, and arguments in one cmake --build, applies the clang-tidy fixes a built preset exports, and runs follow-up commands' }),
    (tasks, { root, taskGraph }) => {
        const byId = new Map(tasks.map((task) => [task.id, task] as const));
        const required = (task: (typeof tasks)[number]) => (taskGraph?.dependencies[task.id] ?? []).flatMap(({ id }) => Array.fromNullishOr(byId.get(id)));
        const steps = Reach(
            tasks,
            tasks.flatMap((task) => required(task).map((dependency) => [dependency, task] as const)),
        )
            .topo()
            .flatMap((task) => task.options.presets.map((step) => ({ task, step, exit: Deferred.makeUnsafe<string, Error | readonly Error[]>() })));
        const follows = ({ task: { options } }: (typeof steps)[number]) => (options.commands ?? []).length > 0;
        const shared = (unit: (typeof steps)[number]) => {
            const {
                task: { options, launch },
                step,
            } = unit;
            return [options.tree, step.configure, step.build, options.__unparsed__, launch.channels, follows(unit) && (step.build === undefined || options.__unparsed__.length > 0)];
        };
        const groups = Array.reduce(steps, Array.empty<Array.NonEmptyArray<(typeof steps)[number]>>(), (grouped, unit) => {
            const after = grouped.findLastIndex((group) => group.some(({ task }) => required(unit.task).includes(task)));
            const at = grouped.findIndex((group, index) => (index > after || (index === after && unit.step.build !== undefined && !follows(unit) && !group.some(follows))) && Equal.equals(shared(Array.headNonEmpty(group)), shared(unit)));
            return Option.getOrElse(Array.modify(grouped, at, Array.append(unit)), () => [...grouped, Array.of(unit)]);
        });
        const perform = Effect.fnUntraced(function* (group: Array.NonEmptyReadonlyArray<(typeof steps)[number]>) {
            const fs = yield* FileSystem.FileSystem;
            const {
                task: {
                    options: { tree, __unparsed__: words },
                },
                step: { configure, build },
            } = Array.headNonEmpty(group);
            const source = new CMakeTree({ workspaceRoot: root, tree });
            const owed = (later: boolean) => (later ? [] : words);
            const follow = group.some(follows);
            const configured = yield* source.configure(configure, build === undefined && !follow ? words : undefined, [...(build ?? []), ...owed(follow)]);
            const [members, absent] = Array.separate(
                yield* Effect.forEach(group, (unit) =>
                    configured.member(unit.task.project).pipe(
                        Effect.map((member) => Result.succeed({ ...unit, ...member, later: follows(unit) || member.fixesDirs.length > 0 })),
                        Effect.catchReason('NxError', 'Unsupported', (_, error) => Effect.succeed(Result.fail({ exit: unit.exit, error }))),
                    ),
                ),
            );
            yield* Effect.forEach(absent, ({ exit, error }) => Effect.andThen(Console.log(error.message), Deferred.fail(exit, error)), { discard: true });
            const compiling = members.filter(({ units }) => build !== undefined && units.length > 0);
            const compiled = Array.isReadonlyArrayNonEmpty(compiling) ? yield* configured.build(build ?? [], compiling, owed(members.some(Struct.get('later'))), ({ later, exit }, ended) => (later ? Effect.void : Deferred.done(exit, ended))) : [];
            const outcomes = new Map(compiled.map(({ member, exit }) => [member, exit] as const));
            yield* Effect.forEach(
                members.filter(({ exit }) => !Deferred.isDoneUnsafe(exit)),
                (member) => {
                    const { task, exit, fixesDirs } = member;
                    const { options, project, launch } = task;
                    const commands = options.commands ?? [];
                    const invoke = Effect.fnUntraced(function* ([program, ...args]: (typeof commands)[number], index: number) {
                        const extra = owed(index < commands.length - 1);
                        const stated = [...args, ...extra];
                        const reports =
                            program === 'ctest'
                                ? yield* fs
                                      .makeTempDirectory({ directory: configured.attempt, prefix: 'ctest-' })
                                      .pipe(Effect.map((attempt) => [...(hasFlag(stated, ['--output-log', '-O']) ? [] : ['--output-log', join(attempt, 'ctest.log')]), ...(hasFlag(stated, ['--output-junit']) ? [] : ['--output-junit', join(attempt, 'junit.xml')])]))
                                : [];
                        const { stdout, stderr } = yield* run([program, ...args, ...reports, ...extra], configured.live);
                        return stdout + stderr;
                    });
                    return (outcomes.get(member) ?? Exit.succeed('')).pipe(
                        Effect.tap(() =>
                            Effect.filter(fixesDirs, (dir) => fs.exists(dir), UNBOUNDED).pipe(
                                Effect.flatMap((dirs) => Effect.forEach(dirs, (dir) => run(['clang-apply-replacements', '--format', '--style=file', dir, ...owed(commands.length > 0)], { ...configured.live, cwd: join(root, project.data.root) }), { discard: true })),
                            ),
                        ),
                        Effect.flatMap((diagnostics) => (launch.channels === undefined ? Effect.forEach(commands, invoke).pipe(Effect.mapError(Array.of)) : Effect.validate(commands, invoke)).pipe(Effect.map((outputs) => [diagnostics, ...outputs].join('')))),
                        Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, launch.spawner),
                        Effect.exit,
                        Effect.flatMap((ended) => Deferred.done(exit, ended)),
                    );
                },
                { discard: true },
            );
        }, Effect.scoped);
        const performed = Effect.forEach(
            groups,
            Effect.fnUntraced(function* (group) {
                const refused = yield* Effect.filter(steps, ({ exit }) => (Deferred.isDoneUnsafe(exit) ? exit.pipe(Deferred.await, Effect.isFailure) : Effect.succeed(false)));
                const [runnable, blocked] = Array.partition(group, (unit) => (refused.some(({ task }) => required(unit.task).includes(task)) ? Result.fail(unit) : Result.succeed(unit)));
                yield* Effect.forEach(blocked, ({ exit }) => Deferred.interrupt(exit), { discard: true });
                yield* Array.isReadonlyArrayNonEmpty(runnable)
                    ? perform(runnable).pipe(
                          Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, Array.headNonEmpty(runnable).task.launch.spawner),
                          Effect.catch((error) => Effect.forEach(runnable, ({ exit }) => Deferred.fail(exit, error), { discard: true })),
                      )
                    : Effect.void;
            }),
            { discard: true },
        );
        return Stream.fromIterable(tasks).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (task) {
                    const exits = yield* Effect.forEach(
                        steps.filter((unit) => unit.task === task),
                        ({ exit }) => exit.pipe(Deferred.await, Effect.exit),
                    );
                    const causes = exits.filter(Exit.isFailure).map(Struct.get('cause'));
                    const failures = causes.filter((cause) => !Cause.hasInterruptsOnly(cause)).flatMap(({ reasons }) => reasons.flatMap((reason) => (Cause.isFailReason(reason) ? Array.ensure(reason.error) : Cause.prettyErrors(Cause.fromReasons([reason])))));
                    const messages = failures.flatMap((error) => (Schema.is(ExitError)(error) && String.isNonEmpty(error.stderr) && String.isNonEmpty(error.stdout) ? [error.stdout, error.message] : [error.message]));
                    const terminalOutput = [...exits.filter(Exit.isSuccess).map(Struct.get('value')), ...messages].filter(String.isNonEmpty).join('\n').slice(-OUTPUT_LIMIT);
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

export { runCmake };
