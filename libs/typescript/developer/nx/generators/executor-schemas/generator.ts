import { formatFiles, getProjects, readJson, type Tree, writeJson } from '@nx/devkit';
import { loadTsFile, resolveImplementation, type SyncGeneratorResult } from '@nx/devkit/internal';
import { Array, Cause, Effect, Equal, JsonSchema, Option, Path, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import { run } from '#/runtime';

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.Struct({ name: Schema.String, executors: Schema.String });
const Collection = Schema.Struct({ executors: Schema.Record(Schema.String, Schema.Struct({ implementation: Schema.String, schema: Schema.String })) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = Effect.fnUntraced(function* (tree: Tree) {
    const path = yield* Path.Path;
    const projects = Object.fromEntries(getProjects(tree));
    const manifests = Object.values(projects)
        .map(({ root }) => path.join(root, 'package.json'))
        .filter((manifest) => tree.exists(manifest));
    const packages = Array.filterMap(manifests, (manifest) => Result.map(Schema.decodeUnknownResult(Manifest)(readJson(tree, manifest)), ({ name, executors }) => ({ name, collection: path.join(path.dirname(manifest), executors) })));
    const listed = yield* Effect.forEach(packages, ({ collection }) => Schema.decodeUnknownEffect(Collection)(readJson(tree, collection)));
    const rows = Array.zip(packages, listed).flatMap(([owner, { executors }]) => Record.collect(executors, (executor, row) => ({ ...row, ...owner, executor })));
    const derived = yield* Effect.forEach(
        rows,
        Effect.fnUntraced(function* ({ name, collection, executor, implementation, schema: at }) {
            const [file = implementation, exported = 'default'] = implementation.split('#');
            const options = pipe(
                Option.liftPredicate(loadTsFile<unknown>(resolveImplementation(file, path.join(tree.root, path.dirname(collection)), name, projects)), Predicate.hasProperty(exported)),
                Option.map(Struct.get(exported)),
                Option.filter(Predicate.hasProperty('options')),
                Option.map(Struct.get('options')),
                Option.filter(Schema.isSchema),
            );
            const found = yield* Effect.fromOption(options, () => new Cause.NoSuchElementError(`${collection} ${executor}: ${implementation} exports no function holding an options schema`));
            const { schema, definitions } = JsonSchema.toDocumentDraft07(Schema.toJsonSchemaDocument(found, { includeAnnotationKey: (key) => key.startsWith('$') || key.startsWith('x-') || key === 'hidden' }));
            const document: object = { $schema: JsonSchema.META_SCHEMA_URI_DRAFT_07, version: 2, ...schema, ...(Record.isEmptyRecord(definitions) ? {} : { definitions }) };
            return { collection, executor, stated: { description: schema['description'], ...(schema['hidden'] === true && { hidden: true }) }, document: [path.join(path.dirname(collection), at), document] as const };
        }),
    );
    const collections = Record.map(Array.groupBy(derived, Struct.get('collection')), (members, collection): object => {
        const collected = readJson<{ readonly executors: Readonly<Record<string, object>> }>(tree, collection);
        return { ...collected, executors: Record.fromEntries(members.map(({ executor, stated }) => [executor, { ...collected.executors[executor], ...stated }])) };
    });
    const written = Record.toEntries({ ...Record.fromEntries(derived.map(Struct.get('document'))), ...collections }).filter(([at, value]) => !(tree.exists(at) && Equal.equals(readJson(tree, at), value)));
    written.forEach(([at, value]) => writeJson(tree, at, value));
    yield* Effect.promise(() => formatFiles(tree));
    return { outOfSyncMessage: 'Executor schema.json files and executors.json rows differ from the options schemas the rows name', outOfSyncDetails: written.map(([at]) => at) } satisfies SyncGeneratorResult;
}, run);

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
