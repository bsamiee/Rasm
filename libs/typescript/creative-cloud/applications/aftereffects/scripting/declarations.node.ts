import { findPackageJSON } from 'node:module';
import { Declaration } from '@rasm/object-model/declaration';
import { run } from '@rasm/process';
import { Array, Cause, Effect, FileSystem, Option, Path, Record, Schema, Stream, String } from 'effect';
import { Ndjson } from 'effect/encoding';

// --- [MODELS] --------------------------------------------------------------------------

const Flag = <const T extends string, const F extends string>(truthy: T, falsy: F) => Schema.Union([Schema.Literal(truthy).transform(true), Schema.Literal(falsy).transform(false)]);
class DocumentationRow extends Schema.Opaque<DocumentationRow, { readonly brand: unique symbol }>()(
    Schema.Struct({
        name: Schema.String,
        description: Schema.NullOr(Schema.String),
        properties: Schema.Array(Schema.Struct({ Name: Schema.String, Type: Schema.String, Access: Flag('R', 'RW'), 'Min Version': Schema.String, Description: Schema.String })),
        methods: Schema.Array(Schema.Struct({ name: Schema.String, returns: Schema.NullOr(Schema.String), since: Schema.NullOr(Schema.String), description: Schema.NullOr(Schema.String), parameters: Schema.Array(Schema.Struct({ Name: Schema.String, Type: Schema.String, Description: Schema.String })) })),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const nonEmpty = (text: string | undefined) => Option.filter(Option.map(Option.fromUndefinedOr(text), String.trim), String.isNonEmpty);
const documents = Effect.gen(function* () {
    const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const manifest = yield* Effect.fromOption(Option.fromNullishOr(findPackageJSON('uxp-after-effects', import.meta.url)), () => new Cause.NoSuchElementError(`uxp-after-effects resolves from no folder above ${import.meta.dirname}`));
    const pages = path.join(path.dirname(manifest), 'src', 'pages', 'after-effects-api');
    const found = yield* files.glob('**/*.md', { root: pages });
    const { stdout } = yield* run(['mq', '--aggregate', '--parallel-threshold', `${found.length}`, '--from-file', path.join(import.meta.dirname, 'declarations.mq'), '--output-format', 'jsonl', ...Array.map(found, (page) => path.join(pages, page))]);
    return stdout;
});
const readMethod = (each: DocumentationRow['methods'][number]) =>
    Declaration.Method.make({
        name: each.name,
        description: Option.fromNullOr(each.description),
        type: Option.fromNullOr(each.returns),
        version: Option.fromNullOr(each.since),
        parameters: Array.map(each.parameters, (argument) => Declaration.Parameter.make({ name: argument.Name, description: nonEmpty(argument.Description), type: nonEmpty(argument.Type) })),
    });
const readDocuments = <E>(rows: Stream.Stream<Uint8Array, E>) =>
    rows.pipe(
        Stream.pipeThroughChannel(Ndjson.decodeSchema(DocumentationRow)()),
        Stream.filter(({ properties, methods }) => Array.isReadonlyArrayNonEmpty(properties) || Array.isReadonlyArrayNonEmpty(methods)),
        Stream.map(({ name, description, properties, methods }) => {
            const fields = Array.map(properties, (each) => Declaration.Field.make({ name: each.Name, description: nonEmpty(each.Description), type: nonEmpty(each.Type), version: nonEmpty(each['Min Version']), readonly: each.Access }));
            return [name, Declaration.cases.Class.make({ name, description: Option.fromNullOr(description), parents: [], constructible: false, fields, methods: Array.map(methods, readMethod) })] as const;
        }),
        Stream.runCollect,
        Effect.map((entries) => Declaration.catalogOf(Record.fromEntries(entries))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { documents, readDocuments };
