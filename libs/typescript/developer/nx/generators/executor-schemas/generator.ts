import { type ExecutorsJson, formatFiles, getProjects, readJson, type Tree, updateJson, writeJson } from '@nx/devkit';
import type { PackageJson, SyncGeneratorResult } from '@nx/devkit/internal';
import { Cause, Effect, Equal, JsonSchema, Option, Path, Predicate, Record, Schema, Struct } from 'effect';
import { getImplementationFactory } from 'nx/src/config/schema-utils';
import { run } from '#/runtime';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORDS = Schema.Array(Schema.String).pipe(Schema.optionalKey).annotate({ description: 'Words after -- of the run, appended after the configured arguments', $default: { $source: 'unparsed' }, hidden: true, 'x-priority': 'internal' });

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = Effect.fnUntraced(function* (tree: Tree) {
    const path = yield* Path.Path;
    const projects = Object.fromEntries(getProjects(tree));
    const roots = Object.values(projects).flatMap(({ root }) => (tree.exists(path.join(root, 'package.json')) ? [root] : []));
    const packages = roots.flatMap((root) => {
        const { name, executors } = readJson<PackageJson>(tree, path.join(root, 'package.json'));
        return executors === undefined ? [] : [{ name, collection: path.join(root, executors) }];
    });
    const rows = packages.flatMap(({ name, collection }) => Object.entries(readJson<ExecutorsJson>(tree, collection).executors ?? {}).flatMap(([executor, row]) => (Predicate.isString(row) ? [] : [{ name, collection, folder: path.dirname(collection), executor, row }])));
    const derived = yield* Effect.forEach(
        rows,
        Effect.fnUntraced(function* ({ name, collection, folder, executor, row }) {
            const options = Option.liftPredicate(getImplementationFactory<unknown>(row.implementation, path.join(tree.root, folder), name, projects)(), Predicate.hasProperty('options')).pipe(Option.map(Struct.get('options')), Option.filter(Schema.isSchema));
            const found = yield* Effect.fromOption(options, () => new Cause.NoSuchElementError(`${collection} ${executor}: ${row.implementation} exports no function holding an options schema`));
            const fields = Predicate.hasProperty(found, 'fields') && Predicate.isObject(found.fields) ? Record.filter(found.fields, Schema.isSchema) : {};
            const { schema, definitions } = JsonSchema.toDocumentDraft07(Schema.toJsonSchemaDocument(Schema.Struct({ ...fields, __unparsed__: WORDS }).annotate({ ...found.ast.annotations }), { includeAnnotationKey: (key) => key.startsWith('$') || key.startsWith('x-') || key === 'hidden' }));
            const document: object = { $schema: JsonSchema.META_SCHEMA_URI_DRAFT_07, version: 2, ...schema, ...(Record.isEmptyRecord(definitions) ? {} : { definitions }) };
            return { collection, executor, row, stated: { ...row, description: schema['description'], ...(schema['hidden'] === true && { hidden: true }) }, at: path.join(folder, row.schema), document };
        }),
    );
    derived.filter(({ at, document }) => !(tree.exists(at) && Equal.equals(readJson(tree, at), document))).forEach(({ at, document }) => writeJson(tree, at, document));
    derived.filter(({ row, stated }) => !Equal.equals(row, stated)).forEach(({ collection, executor, stated }) => updateJson(tree, collection, (held: ExecutorsJson) => ({ ...held, executors: { ...held.executors, [executor]: stated } })));
    yield* Effect.promise(() => formatFiles(tree));
    return { outOfSyncMessage: 'Executor schema.json files and executors.json rows differ from the options schemas the rows name', outOfSyncDetails: tree.listChanges().map((change) => change.path) } satisfies SyncGeneratorResult;
}, run);

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
