import { HostError } from '@rasm/object-model/host-error';
import { Unmatched } from '@rasm/search/unmatched';
import { Cause, Effect, Option, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Wire = Schema.Union([
    Schema.TaggedStruct('Value', { value: Schema.optionalKey(Schema.Json) }),
    Unmatched.stated,
    Schema.TaggedStruct('IllegalArgument', { message: Schema.String }),
    Schema.TaggedStruct('Thrown', { message: Schema.String, number: Schema.optionalKey(Schema.Finite), line: Schema.optionalKey(Schema.Int) }),
]).pipe(Schema.toTaggedUnion('_tag'));
const Json = Schema.fromJsonString(Wire);
const Completion = Object.assign(Wire, {
    Json,
    UriComponent: Schema.StringFromUriComponent.pipe(Schema.decodeTo(Json)),
    decode: <S extends Schema.Constraint>(success: S, subject: string) =>
        Effect.fnUntraced(function* (completion: typeof Wire.Type) {
            return yield* Wire.match(completion, {
                Value: ({ value }) => Schema.decodeEffect(success)(value),
                Unmatched: (unmatched) => unmatched,
                IllegalArgument: ({ message }) => new Cause.IllegalArgumentError(message),
                Thrown: (failed) => (failed.line === undefined ? HostError.refused(subject)(failed) : HostError.thrown(`${subject}: ${failed.message}`, Option.some(failed.line))(failed)),
            });
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Completion };
