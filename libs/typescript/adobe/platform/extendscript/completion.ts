import { HostError } from '@rasm/object-model/host-error';
import { Unmatched } from '@rasm/search/unmatched';
import { Cause, type Effect, flow, Option, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Wire = Schema.Union([
    Schema.TaggedStruct('Value', { value: Schema.optionalKey(Schema.Json) }),
    Unmatched.Stated,
    Schema.TaggedStruct('IllegalArgument', { message: Schema.String }),
    Schema.TaggedStruct('Thrown', { message: Schema.String, number: Schema.optionalKey(Schema.Finite), line: Schema.optionalKey(Schema.Int) }),
]).pipe(Schema.toTaggedUnion('_tag'));
const Json = Schema.fromJsonString(Wire);
const Completion = Object.assign(Wire, {
    Json,
    UriComponent: Schema.StringFromUriComponent.pipe(Schema.decodeTo(Json)),
    decode: <S extends Schema.Constraint>(success: S, subject: string): ((completion: typeof Wire.Type) => Effect.Effect<S['Type'], Schema.SchemaError | Unmatched | Cause.IllegalArgumentError | HostError, S['DecodingServices']>) =>
        Wire.match({
            Value: flow(Struct.get('value'), Schema.decodeUnknownEffect(success)),
            Unmatched: (unmatched) => unmatched,
            IllegalArgument: ({ message }) => new Cause.IllegalArgumentError(message),
            Thrown: (failed) => (failed.line === undefined ? HostError.refused(subject) : HostError.thrown([subject, failed.message].filter(String.hasNonWhitespace).join(': '), Option.some(failed.line)))(failed),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Completion };
