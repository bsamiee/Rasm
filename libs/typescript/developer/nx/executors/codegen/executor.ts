import { symlink } from 'node:fs/promises';
import { basename, dirname, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { getOutputs, interpolate } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Boolean, Cause, Effect, Exit, FileSystem, Match, Predicate, Record, Schema, Stream } from 'effect';
import { ExecutorCommand } from '#/command';
import { install } from '#/delivery/install';
import { executor } from '#/executor';
import { Generator } from '#/generator';

// --- [OPERATIONS] ----------------------------------------------------------------------

const attributeOf = ({ package: name, system }: Extract<typeof Generator.Source.Type, { readonly package: string }>) => (system === undefined ? name : `packages.${system}.${name}`);

const outputs = Schema.decodeUnknownEffect(Schema.fromJsonString(Schema.Array(Schema.Struct({ outputs: Schema.Struct({ out: Schema.NonEmptyString }) }))));

const realize = Effect.fnUntraced(function* (root: string, attributes: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const build = Effect.fnUntraced(function* (chosen: readonly string[]) {
        const link = join(yield* fs.makeTempDirectoryScoped(), 'package');
        const flake = `git+${pathToFileURL(root).href}`;
        const built = yield* chosen.length === 0 ? Effect.succeed([]) : run(['nix', 'build', '--json', '--no-update-lock-file', '--out-link', link, ...chosen.map((attribute) => `${flake}#${attribute}`)], { cwd: root }).pipe(Effect.flatMap(({ stdout }) => outputs(stdout)));
        return yield* Effect.all(Record.fromIterableWith(chosen.entries(), ([index, attribute]) => [attribute, Effect.fromNullishOr(built[index]?.outputs.out)]));
    });
    return yield* build(attributes).pipe(
        Effect.map(Record.map(Effect.succeed)),
        Effect.catch((error) =>
            Effect.forEach(attributes, (attribute) =>
                (attributes.length === 1 ? Effect.fail(error) : build([attribute]).pipe(Effect.flatMap((built) => Effect.fromNullishOr(built[attribute])))).pipe(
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
            const loaded = yield* Effect.forEach(
                tasks,
                ({ id, project, options: { generators } }) =>
                    Generator.load(root, generators).pipe(
                        Effect.exit,
                        Effect.map((producers) => ({ id, project, producers })),
                    ),
                { concurrency: 'unbounded' },
            );
            const packages = yield* realize(root, Array.dedupe(loaded.flatMap(({ producers }) => Exit.match(producers, { onFailure: Array.empty<string>, onSuccess: (held) => Generator.sources(held).flatMap((source) => ('package' in source ? [attributeOf(source)] : [])) }))));
            const generate = Effect.fnUntraced(function* ({ project, producers }: (typeof loaded)[number]) {
                const fs = yield* FileSystem.FileSystem;
                const home = project.data.root;
                const node = (name: string) => Effect.fromNullishOr(projectGraph.nodes[name]).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`project ${name}`)));
                const locate = Match.type<typeof Generator.Source.Type>().pipe(
                    Match.when({ package: Match.string }, (source) => packages[attributeOf(source)] ?? Effect.die(source)),
                    Match.when({ file: Match.string }, ({ file }) => Effect.succeed(join(root, home, file))),
                    Match.when({ target: Match.string }, ({ project: name, target, output }) =>
                        Effect.flatMap(node(name), ({ data }) => {
                            const configuration = data.targets?.[target]?.defaultConfiguration;
                            const written = getOutputs(projectGraph.nodes, { project: name, target, ...(configuration !== undefined && { configuration }) }, {}).filter((at) => output === undefined || basename(at) === output);
                            return Predicate.isTupleOf(written, 1) ? Effect.succeed(join(root, written[0])) : new Cause.NoSuchElementError(`one output ${output ?? ''} of ${name}:${target} in ${written.join(', ')}`);
                        }),
                    ),
                    Match.orElse(({ project: name }) => Effect.map(node(name), ({ data }) => join(root, data.root))),
                );
                const installed = yield* Effect.filter(Array.dedupe(Array.scan(home.split('/'), '.', (at, name) => join(at, name)).map((at) => join(at, 'node_modules'))), (at) => fs.exists(join(root, at)));
                const placed = yield* Effect.forEach(
                    Record.toEntries(yield* producers),
                    ([output, producer]) =>
                        Effect.gen(function* () {
                            const at = interpolate(Generator.template(output), { projectRoot: home, projectName: project.name });
                            const workspace = join(yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath), 'workspace');
                            const stage = join(workspace, home);
                            const link = Effect.forEach(
                                installed,
                                (held) => Effect.andThen(fs.makeDirectory(dirname(join(workspace, held)), { recursive: true }), Effect.promise(() => symlink(join(root, held), join(workspace, held), 'junction')).pipe(Effect.when(Effect.map(fs.exists(join(workspace, held)), Boolean.not)))),
                                { discard: true },
                            );
                            const made = yield* 'source' in producer
                                ? Effect.flatMap(locate(producer.source), (tree) =>
                                      Array.match(producer.commands, {
                                          onEmpty: () => Effect.succeed(join(tree, output)),
                                          onNonEmpty: (commands) =>
                                              install([[tree, stage]], install.writable).pipe(
                                                  Effect.andThen(link),
                                                  Effect.andThen(Effect.forEach(commands, (command) => ExecutorCommand.run(ExecutorCommand.make({ command }), { root: stage, cwd: '.', __unparsed__: [] }), { discard: true })),
                                                  Effect.as(join(workspace, at)),
                                              ),
                                      }),
                                  )
                                : Effect.gen(function* () {
                                      const located = yield* Effect.all(Record.map(producer.sources, locate));
                                      yield* Effect.andThen(fs.makeDirectory(stage, { recursive: true }), link);
                                      const contents = yield* producer.make(located, stage);
                                      const files = Predicate.isString(contents) || contents instanceof Uint8Array ? { '.': contents } : (contents ?? {});
                                      yield* Effect.forEach(
                                          Record.toEntries<string, string | Uint8Array>(files),
                                          ([name, held]) => {
                                              const file = join(workspace, at, name);
                                              return Effect.andThen(fs.makeDirectory(dirname(file), { recursive: true }), Predicate.isString(held) ? fs.writeFileString(file, held) : fs.writeFile(file, held));
                                          },
                                          { concurrency: 'unbounded', discard: true },
                                      );
                                      return join(workspace, at);
                                  });
                            return [made, resolve(root, at)] as const;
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
