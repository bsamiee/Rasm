import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Option, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const cases = {
    Invalid: {},
    Refused: {},
    Unavailable: {},
    Cancelled: {},
    Thrown: { line: Schema.OptionFromOptionalKey(Schema.Int) },
} as const;
const SEVERITY = {
    Invalid: 'Info',
    Refused: 'Info',
    Unavailable: 'Warn',
    Cancelled: 'Info',
    Thrown: 'Info',
} as const satisfies Record<keyof typeof cases, LogLevel.Severity>;

// --- [ERRORS] --------------------------------------------------------------------------

class ObjectModelError extends Schema.TaggedError<ObjectModelError, { readonly brand: unique symbol }>()('ObjectModelError', {
    ...ReasonError.fields(cases),
    number: Schema.OptionFromOptionalKey(Schema.Int),
}) {
    // --- [CONSTRUCTORS]

    static readonly #numbered = Schema.decodeUnknownOption(Schema.Struct({ number: Schema.Int }));
    static readonly of = (reason: ObjectModelError['reason'], subject: string) => (cause?: unknown) => {
        const number = ObjectModelError.#numbered(cause).pipe(Option.map(Struct.get('number')));
        const base = ReasonError.input(reason, subject, cause);
        return ObjectModelError.make({
            ...base,
            number,
            message: Option.match(number, { onNone: () => base.message, onSome: (code) => `${base.message} (error ${code})` }),
        });
    };
    static readonly invalid = (subject: string) => ObjectModelError.of({ _tag: 'Invalid' }, subject);
    static readonly refused = (subject: string) => ObjectModelError.of({ _tag: 'Refused' }, subject);
    static readonly unavailable = (subject: string) => ObjectModelError.of({ _tag: 'Unavailable' }, subject);
    static readonly thrown = (subject: string, line: Option.Option<number>) => ObjectModelError.of({ _tag: 'Thrown', line }, subject);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return SEVERITY[this.reason._tag];
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return { ...ReasonError.attributes(this), ...Record.getSomes({ number: this.number }) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectModelError };
