import { ObjectModelError } from '@rasm/object-model/errors';
import { Data, Effect, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Numbered {
    readonly text: string;
    readonly line: (at: number) => Option.Option<number>;
}

const Reply = Schema.TaggedUnion({ Value: { value: Schema.Struct({ result: Schema.optionalKey(Schema.Json) }) }, IllegalArgument: { message: Schema.String }, Thrown: { message: Schema.String, number: Schema.optionalKey(Schema.Finite), line: Schema.optionalKey(Schema.Int) } });

class CompiledScript extends Data.Class<{ readonly label: string; readonly program: Numbered; readonly source: Numbered; readonly risks?: readonly { readonly hangs: boolean; readonly message: string; readonly line: Option.Option<number> }[] | undefined }> {
    decode<S extends Schema.Constraint>(result: S) {
        const decodeResult = Schema.decodeEffect(result);
        const settle = Reply.match({
            Value: ({ value }): Effect.Effect<Option.Option<S['Type']>, ObjectModelError | Schema.SchemaError, S['DecodingServices']> => Option.fromUndefinedOr(value.result).pipe(Option.map(decodeResult), Effect.transposeOption),
            IllegalArgument: ({ message }) => ObjectModelError.invalid(message)(),
            Thrown: (failed) => this.locate(ObjectModelError.thrown(`${this.label}: ${failed.message}`, Option.fromUndefinedOr(failed.line))(failed)),
        });
        return (reply: unknown) => decodeReply(reply).pipe(Effect.mapError(ObjectModelError.refused(`reply to ${this.label}`)), Effect.flatMap(settle));
    }
    locate(error: ObjectModelError): ObjectModelError {
        return ObjectModelError.fields.reason.matchOrElse(error.reason, { Thrown: ({ line }) => ObjectModelError.thrown(error.subject, Option.flatMap(line, this.source.line))(error.cause) }, () => error);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReply = Schema.decodeUnknownEffect(Schema.StringFromUriComponent.pipe(Schema.decodeTo(Schema.fromJsonString(Reply))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { CompiledScript };
