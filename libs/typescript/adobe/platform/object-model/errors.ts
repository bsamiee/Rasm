import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, Option, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class ObjectModelError extends ReasonError.extend<ObjectModelError>('ObjectModelError')({
    _tag: Schema.tag('ObjectModelError'),
    reason: Schema.TaggedUnion({ Invalid: {}, Refused: {}, Unavailable: {}, Cancelled: {}, Thrown: { line: Schema.OptionFromOptionalKey(Schema.Int) } }),
    number: Schema.OptionFromOptionalKey(Schema.Int),
}) {
    static readonly severity = { Invalid: 'Info', Refused: 'Info', Unavailable: 'Warn', Cancelled: 'Info', Thrown: 'Info' } as const;
    static readonly #numbered = Schema.decodeUnknownOption(Schema.Struct({ number: Schema.Int }));
    static readonly from = (reason: ObjectModelError['reason'], subject: string) => (cause?: unknown) => {
        const number = Option.map(ObjectModelError.#numbered(cause), Struct.get('number'));
        const message = ReasonError.format(reason, subject);
        return ObjectModelError.make({ reason, subject, number, ...(cause !== undefined && { cause }), message: Option.match(number, { onNone: () => message, onSome: (code) => `${message} (error ${code})` }) });
    };
    static readonly invalid = (subject: string) => ObjectModelError.from({ _tag: 'Invalid' }, subject);
    static readonly refused = (subject: string) => ObjectModelError.from({ _tag: 'Refused' }, subject);
    static readonly unavailable = (subject: string) => ObjectModelError.from({ _tag: 'Unavailable' }, subject);
    static readonly thrown = (subject: string, line: Option.Option<number>) => ObjectModelError.from({ _tag: 'Thrown', line }, subject);

    override get [ErrorReporter.attributes]() {
        return { ...super[ErrorReporter.attributes], ...Record.getSomes({ number: this.number }) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectModelError };
