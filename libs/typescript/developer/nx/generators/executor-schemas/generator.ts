import { type ExecutorsJson, formatFiles, getProjects, readJson, type Tree, updateJson, writeJson } from '@nx/devkit';
import { loadTsFile, type PackageJson, requireWithTsconfigFallback, resolveImplementation, type SyncGeneratorResult } from '@nx/devkit/internal';
import { Array, Cause, Effect, Equal, JsonSchema, Option, Path, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { NxRuntime } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

const WORDS = Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ $default: { $source: 'unparsed' }, hidden: true, 'x-priority': 'internal' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const generate = (tree: Tree) =>
    NxRuntime(
        Effect.gen(function* () {
            const path = yield* Path.Path;
            const projects = Record.fromEntries(getProjects(tree));
            const rows = Record.values(projects).flatMap(({ root }) => {
                const manifestPath = path.join(root, 'package.json');
                const manifest = tree.exists(manifestPath) ? readJson<PackageJson>(tree, manifestPath) : undefined;
                return UndefinedOr.match(manifest?.executors, {
                    onUndefined: () => [],
                    onDefined: (collectionFile) => {
                        const collection = path.join(root, collectionFile);
                        return Record.toEntries(readJson<ExecutorsJson>(tree, collection).executors ?? {}).flatMap(([executor, row]) => (Predicate.isString(row) ? [] : [{ name: manifest?.name ?? '', collection, folder: path.dirname(collection), executor, row }]));
                    },
                });
            });
            const derived = yield* Effect.forEach(
                rows,
                Effect.fnUntraced(function* ({ name, collection, folder, executor, row }) {
                    const [moduleSpec = '', exportName] = row.implementation.split('#');
                    const modulePath = resolveImplementation(moduleSpec, path.join(tree.root, folder), name, projects);
                    const loaded: unknown = /\.[cm]?ts$/v.test(modulePath) ? loadTsFile(modulePath) : requireWithTsconfigFallback(modulePath);
                    const impl = Predicate.isObject(loaded) ? UndefinedOr.match(exportName, { onUndefined: () => ('default' in loaded ? loaded['default'] : loaded), onDefined: (key) => loaded[key] }) : loaded;
                    const options = Option.liftPredicate(impl, Predicate.hasProperty('options')).pipe(Option.map(Struct.get('options')), Option.filter(Schema.isSchema));
                    const optionsSchema = yield* Effect.fromOption(options, () => new Cause.NoSuchElementError(`${collection} ${executor}: ${row.implementation} exports no function holding an options schema`));
                    const fields = Predicate.hasProperty(optionsSchema, 'fields') && Predicate.isObject(optionsSchema.fields) ? Record.filter(optionsSchema.fields, Schema.isSchema) : {};
                    const { schema, definitions } = JsonSchema.toDocumentDraft07(Schema.toJsonSchemaDocument(Schema.Struct({ ...fields, __unparsed__: WORDS }).annotate({ ...optionsSchema.ast.annotations }), { includeAnnotationKey: (key) => key.startsWith('$') || key.startsWith('x-') || key === 'hidden' }));
                    const document = { $schema: JsonSchema.META_SCHEMA_URI_DRAFT_07, version: 2, ...schema, ...(!Record.isEmptyRecord(definitions) && { definitions }) };
                    return { collection, executor, row, nextRow: { ...Struct.omit({ ...row, hidden: undefined }, ['hidden']), description: schema['description'], ...(schema['hidden'] === true && { hidden: true }) }, schemaPath: path.join(folder, row.schema), document };
                }),
            );
            derived.filter(({ schemaPath, document }) => !tree.exists(schemaPath) || !Equal.equals(readJson(tree, schemaPath), document)).forEach(({ schemaPath, document }) => writeJson(tree, schemaPath, document));
            derived.filter(({ row, nextRow }) => !Equal.equals(row, nextRow)).forEach(({ collection, executor, nextRow }) => updateJson(tree, collection, (json: ExecutorsJson) => ({ ...json, executors: { ...json.executors, [executor]: nextRow } })));
            yield* Array.isReadonlyArrayNonEmpty(tree.listChanges()) ? Effect.tryPromise({ try: () => formatFiles(tree), catch: (cause) => new Cause.UnknownError(cause, 'Failed to format generated executor schemas') }) : Effect.void;
            return { outOfSyncMessage: 'schema.json files and executors.json rows differ from the options schemas of their executors', outOfSyncDetails: tree.listChanges().map(Struct.get('path')) } satisfies SyncGeneratorResult;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
