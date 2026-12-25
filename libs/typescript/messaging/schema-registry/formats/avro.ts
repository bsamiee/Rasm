import { Buffer } from 'node:buffer';
import { AVRO_TYPE, AvroDeserializer, type AvroSerdeConfig, AvroSerializer, type SchemaInfo } from '@confluentinc/schemaregistry';
import avro, { type ForSchemaOptions } from 'avsc';
import { Array, Chunk, Equal, Function, identity, Match, MutableRef, Predicate, Record, Schema, SchemaIssue, UndefinedOr } from 'effect';
import { SchemaFormat } from '#/format';

// --- [TYPES] ---------------------------------------------------------------------------

type Definition = Parameters<typeof avro.Type.forSchema>[0];
type ClientType = Awaited<ReturnType<AvroDeserializer['toType']>>[0];

class CopyingSerializer extends AvroSerializer {
    override serialize(...[topic, message, headers]: Parameters<AvroSerializer['serialize']>) {
        return super.serialize(topic, toBuffers(message), headers);
    }

    override fieldTransform(...[context, fieldTransform, message]: Parameters<AvroSerializer['fieldTransform']>): Promise<unknown> {
        return this.toType(context.target).then(([type]) => super.fieldTransform(context, fieldTransform, type.isValid(message) ? type.clone(message) : message));
    }
}

class AvroSchemaFormat<S extends Schema.Top> extends SchemaFormat<S['Type'], S['DecodingServices'], S['EncodingServices']> {
    readonly #definition: Definition;

    constructor(message: S, { definition, serde, ...registration }: Pick<SchemaInfo, 'references' | 'metadata' | 'ruleSet'> & { readonly definition: Definition; readonly serde?: AvroSerdeConfig }) {
        const info = { ...registration, schemaType: AVRO_TYPE, schema: SchemaFormat.encodeDefinition(definition) };
        super({
            message,
            info,
            Serializer: CopyingSerializer,
            Deserializer: class extends AvroDeserializer {
                override executeRules(...[subject, topic, mode, source, target, ...rest]: Parameters<AvroDeserializer['executeRules']>): Promise<unknown> {
                    const transformed: Promise<unknown> = super.executeRules(subject, topic, mode, source, target, ...rest);
                    return Promise.all([transformed, this.toType(target ?? info), this.toType(info)]).then(([value, [writer], [reader]]): unknown => {
                        const resolver = resolverOf(reader)(writer);
                        return resolver === null || !writer.isValid(value) ? value : reader.fromBuffer(writer.toBuffer(value), resolver);
                    });
                }
            },
            config: { ...serde },
        });
        this.#definition = definition;
    }

    binary({ writer, ...options }: Partial<ForSchemaOptions> & { readonly writer?: Definition } = {}): Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']> {
        const parse = (definition: Definition) => avro.Type.forSchema(definition, { ...options, registry: { ...options.registry } });
        const type = parse(this.#definition);
        const resolver = UndefinedOr.map(writer, (writerSchema) => type.createResolver(parse(writerSchema)));
        return Schema.Uint8Array.pipe(
            Schema.decodeTo(Schema.Unknown, {
                decode: SchemaFormat.attempt((bytes: Uint8Array): unknown => type.fromBuffer(bytes, resolver)),
                encode: SchemaFormat.attempt((value: unknown) => {
                    const issues = MutableRef.make(Chunk.empty<SchemaIssue.Issue>());
                    type.isValid(value, {
                        errorHook: (path, invalid, expected) => {
                            MutableRef.update(issues, Chunk.append(new SchemaIssue.Pointer(path, new SchemaIssue.InvalidValue({ expected: expected.toString() }, invalid))));
                        },
                    });
                    return issues.pipe(
                        MutableRef.get,
                        Chunk.toReadonlyArray,
                        Array.match({
                            onEmpty: () => type.toBuffer(value),
                            onNonEmpty: (all) => {
                                throw new Schema.SchemaError(new SchemaIssue.Composite(Schema.Unknown.ast, all, value));
                            },
                        }),
                    );
                }),
            }),
            Schema.decodeTo(this.message),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolverOf = Function.memoize((reader: ClientType) => Function.memoize((writer: ClientType) => (Equal.equals(reader.schema({ exportAttrs: true }), writer.schema({ exportAttrs: true })) ? null : reader.createResolver(writer, { ignoreNamespaces: true }))));

const toBuffers = (value: unknown): unknown =>
    Match.value(value).pipe(
        Match.when(Predicate.isUint8Array, ({ buffer, byteOffset, byteLength }) => Buffer.from(buffer, byteOffset, byteLength)),
        Match.when(
            (input: unknown) => Array.isArray(input),
            (items) => items.map(toBuffers),
        ),
        Match.when(isPlain, (record) => Record.map(record, toBuffers)),
        Match.orElse(identity),
    );

const isPlain = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => {
    const prototype: unknown = Predicate.isObject(value) ? Object.getPrototypeOf(value) : undefined;
    return prototype === Object.prototype || prototype === null;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AvroSchemaFormat };
