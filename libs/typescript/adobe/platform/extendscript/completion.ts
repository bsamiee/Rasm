import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { type Effect, flow, Option, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Envelope = Schema.Union([
    Schema.TaggedStruct('Value', { value: Schema.optionalKey(Schema.Json) }),
    SearchError.Stated,
    Schema.TaggedStruct('IllegalArgument', { message: Schema.String }),
    Schema.TaggedStruct('Thrown', { message: Schema.String, number: Schema.optionalKey(Schema.Finite), line: Schema.optionalKey(Schema.Int) }),
]).pipe(Schema.toTaggedUnion('_tag'));
const Json = Schema.fromJsonString(Envelope);
const Completion = Object.assign(Envelope, {
    Json,
    UriComponent: Schema.StringFromUriComponent.pipe(Schema.decodeTo(Json)),
    decode: <S extends Schema.Constraint>(success: S, subject: string): ((completion: typeof Envelope.Type) => Effect.Effect<S['Type'], Schema.SchemaError | SearchError | ObjectModelError, S['DecodingServices']>) =>
        Envelope.match({
            Value: flow(Struct.get('value'), Schema.decodeUnknownEffect(success)),
            SearchError: (searchError) => searchError,
            IllegalArgument: ({ message }) => ObjectModelError.invalid(message)(),
            Thrown: (failed) => (failed.line === undefined ? ObjectModelError.refused(subject) : ObjectModelError.thrown([subject, failed.message].filter(String.hasNonWhitespace).join(': '), Option.some(failed.line)))(failed),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Completion };
