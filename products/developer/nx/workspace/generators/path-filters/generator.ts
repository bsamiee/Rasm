import { posix } from 'node:path';
import { createProjectGraphAsync, escapeGlob, formatFiles, readNxJson, type Tree, writeJson } from '@nx/devkit';
import { findMatchingProjects, type SyncGeneratorResult } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Reach } from '@rasm/nx/reach';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Equal, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import { getInputs } from 'nx/src/hasher/task-hasher';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE_ROOT = '{workspaceRoot}/';

// --- [MODELS] --------------------------------------------------------------------------

const Names = Schema.Array(Schema.NonEmptyString);
const Filter = Schema.Struct({
    projects: Names.pipe(Schema.withDecodingDefaultKey(Effect.succeed(['*']))),
    targets: Names,
    configuration: Schema.optionalKey(Schema.NonEmptyString),
    metadata: Schema.Record(Schema.String, Names).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});
class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        output: NxWorkspace.Root.pipe(Schema.withDecodingDefaultKey(Effect.succeed('.github/path-filters.json'))),
        filters: Schema.Record(Schema.String, Filter).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }),
) {}

const decodeOptions = Schema.decodeEffect(Options);
const decodeFilters = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Array(Schema.String))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = (tree: Tree, raw: typeof Options.Encoded = {}) =>
    Runtime(
        Effect.gen(function* () {
            const nxJson = readNxJson(tree) ?? {};
            const { output, filters } = yield* decodeOptions({ ...nxJson.sync?.generatorOptions?.['@rasm/nx-workspace:path-filters'], ...raw });
            const graph = yield* Effect.tryPromise({ try: () => createProjectGraphAsync(), catch: NxError.from({ _tag: 'Unavailable' }, output) });
            const dependencies = (name: string) => (graph.dependencies[name] ?? []).map(Struct.get('target')).filter((target) => target in graph.nodes);
            const document = Record.map(filters, ({ projects, targets, configuration, metadata }) => {
                const selected = findMatchingProjects([...projects], graph.nodes).filter((name) => {
                    const data = graph.nodes[name]?.data;
                    const declared = Array.flatMapNullishOr(targets, (target) => data?.targets?.[target]);
                    return declared.some(({ configurations }) => configuration === undefined || configurations?.[configuration] !== undefined) && Record.every(metadata, (accepted, key) => Array.ensure<unknown>(data?.metadata?.[key]).some((held) => Predicate.isString(held) && accepted.includes(held)));
                });
                const inputs = Record.values(createTaskGraph(graph, {}, selected, [...targets], configuration, {}).tasks).map((task) => ({ owner: task.target.project, ...getInputs(task, graph, nxJson) }));
                const referenced = inputs.flatMap(({ projectInputs }) =>
                    projectInputs.flatMap(({ projects: patterns, dependencies: followed }) => {
                        const named = findMatchingProjects(patterns, graph.nodes);
                        return followed === true ? Reach.from(named, dependencies) : named;
                    }),
                );
                const folders = Array.flatMapNullishOr(Array.dedupe([...Reach.from([...selected, ...inputs.map(Struct.get('owner'))], dependencies), ...referenced]), (name) => graph.nodes[name]?.data.root);
                const files = inputs
                    .flatMap(({ selfInputs, depsFilesets }) => [...selfInputs, ...depsFilesets])
                    .flatMap((input) => ('fileset' in input && input.fileset.startsWith(WORKSPACE_ROOT) ? [input.fileset.slice(WORKSPACE_ROOT.length)] : []))
                    .filter((glob) => !folders.some((root) => glob.startsWith(`${root}/`)));
                return Array.dedupe([...folders.map((root) => posix.join(escapeGlob(root), '**')), ...files]).toSorted(Order.String);
            });
            const changed = !Record.isEmptyRecord(filters) && !Equal.equals(Option.fromNullishOr(tree.read(output, 'utf-8')).pipe(Option.flatMap(decodeFilters), Option.getOrUndefined), document);
            yield* changed ? Effect.sync(() => writeJson(tree, output, document)).pipe(Effect.andThen(Effect.tryPromise({ try: () => formatFiles(tree), catch: NxError.from({ _tag: 'Refused', detail: 'Could not format path filters' }, output) }))) : Effect.void;
            return { outOfSyncMessage: `${output} lists other files than the selected projects and their tasks depend on`, outOfSyncDetails: changed ? [output] : [] } satisfies SyncGeneratorResult;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
