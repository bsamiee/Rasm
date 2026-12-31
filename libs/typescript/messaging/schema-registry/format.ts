import type { Client, Deserializer, DeserializerConfig, RuleRegistry, SchemaInfo, SerdeType, Serializer, SerializerConfig } from '@confluentinc/schemaregistry';
import { Data, Effect, Formatter, Schema, SchemaGetter, SchemaIssue } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Serde<Instance> = new (client: Client, serdeType: SerdeType, config: SerializerConfig & DeserializerConfig, rules?: RuleRegistry) => Instance;

interface MessageSerializer extends Serializer {
    readonly serialize: Serializer['serialize'];
}

interface MessageDeserializer extends Deserializer {
    readonly deserialize: Deserializer['deserialize'];
}

class SchemaFormat<A, RD = never, RE = never> extends Data.Class<{ readonly info: SchemaInfo & { readonly schemaType: string }; readonly message: Schema.Codec<A, unknown, RD, RE>; readonly Serializer: Serde<MessageSerializer>; readonly Deserializer: Serde<MessageDeserializer>; readonly config: object }> {
    protected static readonly encodeDefinition = Schema.encodeUnknownSync(Schema.fromJsonString(Schema.Unknown));

    protected static readonly attempt = <Input, Output>(run: (input: Input) => Output) =>
        SchemaGetter.transformEffect<Output, Input>((input, options) => Effect.try({ try: () => run(input), catch: (cause) => (Schema.isSchemaError(cause) ? cause.issue : new SchemaIssue.InvalidValue({ message: Formatter.format(cause) }, input, options)) }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaFormat };
