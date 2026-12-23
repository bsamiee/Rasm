import { basename, dirname, join, resolve } from 'node:path';
import { getOutputs, interpolate } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, FileSystem, Predicate, Record, Schema, Stream } from 'effect';
import { ExecutorCommand } from '#/command';
import { install } from '#/delivery/install';
import { executor } from '#/executor';
import { Generator } from '#/generator';

// --- [OPERATIONS] ----------------------------------------------------------------------

const realize = Effect.fnUntraced(function* (root: string, attributes: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const build = Effect.fnUntraced(function* (chosen: readonly string[]) {
        const link = join(yield* fs.makeTempDirectoryScoped(), 'package');
        yield* chosen.length === 0 ? Effect.void : run(['nix', 'build', '--no-update-lock-file', '--out-link', link, ...chosen.map((attribute) => `.#${attribute}`)], { cwd: root });
        return yield* Effect.all(Record.fromIterableWith(chosen.entries(), ([index, attribute]) => [attribute, fs.realPath(index === 0 ? link : `${link}-${index}`)]));
    });
    return yield* build(attributes).pipe(
        Effect.map(Record.map(Effect.succeed)),
        Effect.catch(() =>
            Effect.forEach(attributes, (attribute) =>
                build([attribute]).pipe(
                    Effect.map((built) => built[attribute] ?? ''),
                    Effect.exit,
                    Effect.map((exit) => [attribute, exit] as const),
                ),
            ).pipe(Effect.map(Record.fromEntries)),
        ),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const codegen = executor.batch(
    Schema.Struct({ generators: Schema.NonEmptyArray(Generator.Module).annotate({ description: 'Modules whose default export maps each output to its producer, or takes the options beside it and returns that map' }) }).annotate({
        description: 'Produces every output of the generator modules in private folders, building the flake packages of a batch in one evaluation, and publishes the outputs of a task together',
    }),
    (tasks, { root, projectGraph, taskGraph }) =>
        Effect.gen(function* () {
            const loaded = tasks.map(({ id, project, options: { generators } }) => ({ id, project, outputs: Generator.load(root, generators) }));
            const packages = yield* realize(root, Array.dedupe(loaded.flatMap(({ outputs }) => Generator.sources(outputs).flatMap(Generator.Source.match({ Package: ({ attribute }) => [attribute], File: () => [], Task: () => [], Project: () => [] })))));
            const generate = Effect.fnUntraced(function* ({ project, outputs }: (typeof loaded)[number]) {
                const fs = yield* FileSystem.FileSystem;
                const home = join(root, project.data.root);
                const node = (name: string) => Effect.fromNullishOr(projectGraph.nodes[name]).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`project ${name}`)));
                const locate = Generator.Source.match({
                    Package: ({ attribute }) => packages[attribute] ?? Effect.die(attribute),
                    File: ({ path }) => Effect.succeed(join(home, path)),
                    Project: ({ name }) => Effect.map(node(name), ({ data }) => join(root, data.root)),
                    Task: ({ project: name, target, output }) =>
                        Effect.flatMap(node(name), ({ data }) => {
                            const configuration = data.targets?.[target]?.defaultConfiguration;
                            const written = getOutputs(projectGraph.nodes, { project: name, target, ...(configuration !== undefined && { configuration }) }, {}).filter((at) => output === undefined || basename(at) === output);
                            return Predicate.isTupleOf(written, 1) ? Effect.succeed(join(root, written[0])) : new Cause.NoSuchElementError(`one output ${output ?? ''} of ${name}:${target} in ${written.join(', ')}`);
                        }),
                });
                const placed = yield* Effect.forEach(
                    Record.toEntries(outputs),
                    ([output, producer]) =>
                        Effect.gen(function* () {
                            const stage = join(yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath), 'project');
                            const folder = yield* Generator.Output.match(producer, {
                                Tree: Effect.fnUntraced(function* ({ source, tools }) {
                                    const tree = yield* locate(source);
                                    yield* tools.length === 0 ? Effect.void : install([[tree, stage]]).pipe(Effect.andThen(fs.symlink(join(home, 'node_modules'), join(stage, 'node_modules'))));
                                    yield* Effect.forEach(tools, (command) => ExecutorCommand.run(ExecutorCommand.make({ command }), { root: stage, cwd: '.', __unparsed__: [] }), { discard: true });
                                    return tools.length === 0 ? tree : stage;
                                }),
                                Made: Effect.fnUntraced(function* ({ sources, make }) {
                                    const located = yield* Effect.all(Record.map(sources, locate));
                                    yield* fs.makeDirectory(stage).pipe(Effect.andThen(fs.symlink(join(home, 'node_modules'), join(stage, 'node_modules'))));
                                    const made = yield* make(located, stage);
                                    const files = Predicate.isString(made) || made instanceof Uint8Array ? { '.': made } : (made ?? {});
                                    yield* Effect.forEach(
                                        Record.toEntries<string, string | Uint8Array>(files),
                                        ([name, contents]) => {
                                            const at = join(stage, output, name);
                                            return Effect.andThen(fs.makeDirectory(dirname(at), { recursive: true }), Predicate.isString(contents) ? fs.writeFileString(at, contents) : fs.writeFile(at, contents));
                                        },
                                        { concurrency: 'unbounded', discard: true },
                                    );
                                    return stage;
                                }),
                            });
                            return [join(folder, output), resolve(root, interpolate(Generator.template(output), { projectRoot: project.data.root, projectName: project.name }))] as const;
                        }),
                    { concurrency: 'unbounded' },
                );
                yield* install(placed);
            }, Effect.scoped);
            const attempts = new Map<string, ReturnType<typeof generate>>();
            yield* Effect.forEach(
                loaded,
                (task) =>
                    Effect.suspend(() => Effect.forEach(taskGraph?.dependencies[task.id] ?? [], ({ id }) => attempts.get(id) ?? Effect.void, { concurrency: 'unbounded', discard: true })).pipe(
                        Effect.andThen(generate(task)),
                        Effect.cached,
                        Effect.map((attempt) => attempts.set(task.id, attempt)),
                    ),
                { discard: true },
            );
            return Stream.fromIterable(attempts).pipe(
                Stream.mapEffect(([task, attempt]) => Effect.matchCause(attempt, { onSuccess: () => ({ task, result: { success: true, terminalOutput: '' } }), onFailure: (cause) => ({ task, result: { success: false, terminalOutput: Cause.pretty(cause) } }) }), { concurrency: 'unbounded', unordered: true }),
            );
        }).pipe(Stream.unwrap),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { codegen };
