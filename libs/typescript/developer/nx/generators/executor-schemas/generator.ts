import { formatFiles, getProjects, readJson, type Tree, writeJson } from '@nx/devkit';
import { loadTsFile, resolveImplementation, type SyncGeneratorResult } from '@nx/devkit/internal';
import { Array, Effect, Equal, JsonSchema, Option, Path, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import { NxError, run } from '#/runtime';

// --- [MODELS] --------------------------------------------------------------------------

const Row = Schema.Struct({ implementation: Schema.String, schema: Schema.String });
const Collection = Schema.Struct({ executors: Schema.Record(Schema.String, Row) });
const Exported = Schema.Struct({ './executors/*': Schema.String });
const Manifest = Schema.Struct({ name: Schema.String, executors: Schema.String, exports: Schema.optionalKey(Exported), publishConfig: Schema.optionalKey(Schema.Struct({ exports: Exported })) }).annotate({
    description: 'The name, executors collection, and ./executors/* export pattern of a plugin package.json, source under exports and built output under publishConfig.exports, each folder matching it holding one executor',
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = Effect.fnUntraced(function* (tree: Tree) {
    const path = yield* Path.Path;
    const projects = Object.fromEntries(getProjects(tree));
    const packages = Array.filterMap(
        Object.values(projects)
            .map(({ root }) => ({ root, manifest: path.join(root, 'package.json') }))
            .filter(({ manifest }) => tree.exists(manifest)),
        ({ root, manifest }) => Result.map(Schema.decodeUnknownResult(Manifest)(readJson(tree, manifest)), (read) => ({ root, read, collection: path.join(root, read.executors) })),
    );
    const rows = yield* Effect.forEach(
        packages,
        Effect.fnUntraced(function* ({ root, read, collection }) {
            const { executors: stated } = yield* Schema.decodeUnknownEffect(Collection)(readJson(tree, collection));
            const patterns = Option.all({ source: Option.fromUndefinedOr(read.exports?.['./executors/*']), built: Option.fromUndefinedOr(read.publishConfig?.exports['./executors/*']) });
            const named = Option.match(patterns, {
                onNone: () => [],
                onSome: ({ source, built }) => {
                    const [folder = '', file = ''] = source.split('*');
                    return tree
                        .children(path.join(root, folder))
                        .filter((name) => tree.isFile(path.join(root, `${folder}${name}${file}`)))
                        .map((name) => ({ name, implementation: built.replace('*', name).replace(/\.js$/u, ''), schema: path.join(root, path.dirname(`${folder}${name}${file}`), 'schema.json') }));
                },
            });
            const folders = new Set(named.map(Struct.get('name')));
            const aliases = Record.collect(
                Record.filter(stated, (_, name) => !folders.has(name)),
                (name, { implementation, schema }) => ({ name, implementation, schema: path.join(path.dirname(collection), schema), stated: true }),
            );
            return [...named.map((row) => ({ ...row, stated: false })), ...aliases].map((row) => ({ ...row, root, package: read.name, collection }));
        }),
    );
    const changed = ([at, value]: readonly [string, object]) => !(tree.exists(at) && Equal.equals(readJson(tree, at), value));
    const derived = yield* Effect.forEach(
        rows.flat(),
        Effect.fnUntraced(function* (row) {
            const [file = row.implementation, exported = 'execute'] = row.implementation.split('#');
            const loaded = yield* Effect.try({ try: (): unknown => loadTsFile(resolveImplementation(file, path.join(tree.root, path.dirname(row.collection)), row.package, projects)), catch: NxError.of({ _tag: 'Unloaded', tool: 'nx' }, path.join(row.root, file)) });
            const module = Option.liftPredicate(loaded, Predicate.isObject);
            const batched = exported === 'execute' && Option.exists(module, (held) => Predicate.hasProperty(held, 'batch'));
            return pipe(
                module,
                Option.flatMapNullishOr((held): unknown => Reflect.get(held, exported)),
                Option.filter(Predicate.hasProperty('options')),
                Option.map(Struct.get('options')),
                Option.filter(Schema.isSchema),
                Option.map((found) => {
                    const { schema, definitions } = JsonSchema.toDocumentDraft07(Schema.toJsonSchemaDocument(found, { includeAnnotationKey: (key) => key.startsWith('$') || key.startsWith('x-') || key === 'hidden' }));
                    return {
                        ...row,
                        batched,
                        description: schema['description'],
                        hidden: Predicate.hasProperty(schema, 'hidden') && schema.hidden === true,
                        document: { $schema: JsonSchema.META_SCHEMA_URI_DRAFT_07, version: 2, ...schema, ...(Record.isEmptyRecord(definitions) ? {} : { definitions }) },
                    };
                }),
            );
        }),
    );
    const declared = Array.getSomes(derived);
    const collections = Record.collect(Array.groupBy(declared, Struct.get('collection')), (collection, members): readonly [string, object] => {
        const listed = readJson<{ readonly executors: Readonly<Record<string, object>> }>(tree, collection);
        const entries = members.map((member) => {
            const row = member.stated
                ? { ...listed.executors[member.name], description: member.description }
                : {
                      implementation: `${member.implementation}#execute`,
                      ...(member.batched && { batchImplementation: `${member.implementation}#batch`, preferBatch: true }),
                      schema: `./${path.relative(path.dirname(collection), member.schema)}`,
                      description: member.description,
                      ...(member.hidden && { hidden: true }),
                  };
            return [member.name, row] as const;
        });
        return [collection, { ...listed, executors: Record.fromEntries(entries) }];
    });
    const written = Array.dedupeWith([...declared.map(({ schema, document }): readonly [string, object] => [schema, document]), ...collections], ([left], [right]) => left === right).filter(changed);
    written.forEach(([to, value]) => writeJson(tree, to, value));
    yield* Effect.promise(() => formatFiles(tree));
    return { outOfSyncMessage: 'Executor schema.json files and executors.json rows differ from the executors each plugin package exports and the options schemas they declare', outOfSyncDetails: written.map(([to]) => to) } satisfies SyncGeneratorResult;
}, run);

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
