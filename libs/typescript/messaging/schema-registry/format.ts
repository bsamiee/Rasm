import type { Client, Deserializer, DeserializerConfig, RuleRegistry, SchemaInfo, SerdeType, Serializer, SerializerConfig } from '@confluentinc/schemaregistry';
import { Data, Effect, Formatter, Schema, SchemaGetter, SchemaIssue } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Serde<Member> = new (client: Client, serdeType: SerdeType, config: SerializerConfig & DeserializerConfig, rules?: RuleRegistry) => Member & { getRuleAction(...request: Parameters<Serializer['getRuleAction']>): ReturnType<Serializer['getRuleAction']> };

class SchemaFormat<A, RD = never, RE = never> extends Data.Class<{
    readonly info: SchemaInfo & { readonly schemaType: string };
    readonly message: Schema.Codec<A, unknown, RD, RE>;
    readonly Serializer: Serde<{ serialize(...message: Parameters<Serializer['serialize']>): ReturnType<Serializer['serialize']>; getSchemaId(...request: Parameters<Serializer['getSchemaId']>): ReturnType<Serializer['getSchemaId']> }>;
    readonly Deserializer: Serde<{ deserialize(...message: Parameters<Deserializer['deserialize']>): ReturnType<Deserializer['deserialize']> }>;
    readonly config: object;
}> {
    protected static readonly encodeDefinition = Schema.encodeUnknownSync(Schema.fromJsonString(Schema.Unknown));

    protected static readonly attempt = <Input, Output>(run: (input: Input) => Output) =>
        SchemaGetter.transformEffect<Output, Input>((input, options) => Effect.try({ try: () => run(input), catch: (cause) => (Schema.isSchemaError(cause) ? cause.issue : new SchemaIssue.InvalidValue({ message: Formatter.format(cause) }, input, options)) }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaFormat };
