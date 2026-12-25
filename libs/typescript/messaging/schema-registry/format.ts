import type { Client, DeserializerConfig, RuleRegistry, SchemaInfo, SerdeType, Serializer, SerializerConfig } from '@confluentinc/schemaregistry';
import { Data, Effect, Formatter, Schema, SchemaGetter, SchemaIssue } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Serde<Members> = new (client: Client, serdeType: SerdeType, config: SerializerConfig & DeserializerConfig, rules?: RuleRegistry) => Members;

class SchemaFormat<A, RD = never, RE = never> extends Data.Class<{
    readonly info: SchemaInfo & { readonly schemaType: string };
    readonly message: Schema.Codec<A, unknown, RD, RE>;
    readonly Serializer: Serde<{ serialize(topic: string, message: unknown, headers?: Record<string, unknown>): Promise<Uint8Array>; getSchemaId(...request: Parameters<Serializer['getSchemaId']>): ReturnType<Serializer['getSchemaId']> }>;
    readonly Deserializer: Serde<{ deserialize(topic: string, payload: Uint8Array, headers?: Record<string, unknown>): Promise<unknown> }>;
    readonly config: object;
}> {
    protected static readonly encodeDefinition = Schema.encodeUnknownSync(Schema.fromJsonString(Schema.Unknown));

    protected static readonly attempt = <Input, Output>(run: (input: Input) => Output) =>
        SchemaGetter.transformEffect<Output, Input>((input, options) => Effect.try({ try: () => run(input), catch: (cause) => (Schema.isSchemaError(cause) ? cause.issue : new SchemaIssue.InvalidValue({ message: Formatter.format(cause) }, input, options)) }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaFormat };
