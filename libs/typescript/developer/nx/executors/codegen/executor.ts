import { join, posix } from 'node:path';
import { getOutputs } from '@nx/devkit/internal';
import { Array, Console, Effect, FileSystem, Option, Path, Schema } from 'effect';
import { ExecutorCommand } from '#/command';
import { install } from '#/delivery/install';
import { executor } from '#/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const codegen = executor(
    Schema.Struct({
        package: Schema.NonEmptyString.annotate({ description: 'Flake attribute built before the commands, each taking its store path as last argument; published itself when no command is stated' }).pipe(Schema.optionalKey),
        commands: executor.defaulted(Schema.Array(ExecutorCommand.Entry), [], 'Commands run in order in the project root, one holding {args.file} once per dependency output the task hashes, each taking a private folder that stands for the project root and writing the declared outputs there'),
        env: executor.env,
        dryRun: executor.dryRun.annotate({ description: 'Prints commands and outputs without running or publishing them, default from NX_DRY_RUN' }),
    }).annotate({ description: 'Builds a flake package, runs generators into a private folder, and publishes every declared output of the target together' }),
    function* ({ package: attribute, commands, __unparsed__, ...options }, { root, project, projectGraph, targetName = '', configurationName, files }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const [folder, links] = yield* Effect.all([fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped()]);
        const link = join(links, 'package');
        const products = yield* Effect.forEach(Array.fromNullishOr(attribute), (at) =>
            ExecutorCommand.run(ExecutorCommand.make({ command: ['nix', 'build', '--no-update-lock-file', '--out-link', link, `.#${at}`] }), { ...options, root, cwd: '.', __unparsed__: [] }).pipe(Effect.andThen(options.dryRun ? Effect.succeed(link) : fs.realPath(link))),
        );
        yield* Effect.forEach(yield* ExecutorCommand.expand(commands, { root, files }), (command) => ExecutorCommand.run(command, { ...options, root, cwd: project.data.root, __unparsed__: [folder, ...products, ...__unparsed__] }), { discard: true });
        const [source = folder] = commands.length === 0 ? products : [];
        const outputs = getOutputs(projectGraph.nodes, { project: project.name, target: targetName, ...(configurationName !== undefined && { configuration: configurationName }) }, {}).map((output) => {
            const local = posix.relative(project.data.root, output);
            return [Option.getOrElse(path.resolveWithin(source, local), () => join(source, output)), join(root, output)] as const;
        });
        yield* options.dryRun ? Effect.forEach(outputs, ([, at]) => Console.log(`would publish: ${at}`), { discard: true }) : install(outputs);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { codegen };
