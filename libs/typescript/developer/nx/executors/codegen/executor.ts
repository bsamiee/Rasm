import { join, posix } from 'node:path';
import { getOutputs } from '@nx/devkit/internal';
import { Array, Cause, Console, Effect, FileSystem, Schema, Stream } from 'effect';
import { install } from '#/delivery/install';
import { executor, ExecutorCommand } from '#/executor';
import { NxWorkspace } from '#/workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

const codegen = executor.batch(
    Schema.Struct({
        package: Schema.NonEmptyString.annotate({ description: 'Flake attribute built before the commands, each taking its store path as last argument; published itself when no command is stated' }).pipe(Schema.optionalKey),
        commands: executor.defaulted(Schema.Array(ExecutorCommand.Entry), [], 'Commands run in order in the project root, each taking a private folder that stands for the project root and writing the declared outputs there'),
        env: executor.env,
        dryRun: executor.dryRun.annotate({ description: 'Prints commands and outputs without running or publishing them, default from NX_DRY_RUN' }),
    }).annotate({ description: 'Builds flake packages of batched tasks in one evaluation, runs generators into a private folder, and publishes every declared output of a target together' }),
    (tasks, { root, projectGraph, taskGraph, configurationName }) => {
        const build = (attributes: readonly string[], dryRun: boolean, ...placed: readonly string[]) => ExecutorCommand.run(ExecutorCommand.make({ command: ['nix', 'build', '--no-update-lock-file', ...placed, ...attributes.map((at) => `.#${at}`)] }), { root, cwd: '.', dryRun, captured: true, __unparsed__: [] });
        const generate = Effect.fnUntraced(function* ({ id, target, project, options: { package: attribute, commands, env, dryRun, __unparsed__ } }: (typeof tasks)[number]) {
            const fs = yield* FileSystem.FileSystem;
            const [folder, links] = yield* Effect.all([fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped()]);
            const link = join(links, 'package');
            const products = yield* Effect.forEach(Array.fromNullishOr(attribute), (at) => Effect.andThen(build([at], dryRun, '--out-link', link), dryRun ? Effect.succeed(link) : fs.realPath(link)));
            const said = yield* Effect.forEach(commands, (command) => ExecutorCommand.run(command, { root, cwd: project.data.root, env: { NX_TASK_TARGET_PROJECT: project.name, ...env }, dryRun, captured: true, __unparsed__: [folder, ...products, ...__unparsed__] }));
            const [source = folder] = commands.length === 0 ? products : [];
            const configuration = taskGraph?.tasks[id]?.target.configuration ?? configurationName;
            const outputs = getOutputs(projectGraph.nodes, { project: project.name, target, ...(configuration !== undefined && { configuration }) }, {}).map((output) => {
                const local = posix.relative(project.data.root, output);
                return [join(source, NxWorkspace.isContained(local) ? local : output), join(root, output)] as const;
            });
            yield* dryRun ? Effect.forEach(outputs, ([, at]) => Console.log(`would publish: ${at}`), { discard: true }) : install(outputs);
            return Array.getSomes(said)
                .map(({ stdout, stderr }) => `${stdout}${stderr}`)
                .join('');
        }, Effect.scoped);
        const attributes = Array.dedupe(tasks.flatMap(({ options }) => (options.dryRun ? [] : Array.fromNullishOr(options.package))));
        return Stream.fromEffect(attributes.length > 1 ? Effect.ignore(build(attributes, false, '--no-link')) : Effect.void).pipe(
            Stream.flatMap(() => Stream.fromIterable(tasks)),
            Stream.mapEffect(
                (task) =>
                    generate(task).pipe(
                        Effect.matchCause({ onSuccess: (terminalOutput) => ({ success: true, terminalOutput }), onFailure: (cause) => ({ success: false, terminalOutput: Cause.pretty(cause) }) }),
                        Effect.map((result) => ({ task: task.id, result })),
                    ),
                { concurrency: 'unbounded', unordered: true },
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { codegen };
