import { Array, ErrorReporter, Formatter, type LogLevel, Option, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Callable = Schema.declare((value): value is (...args: readonly unknown[]) => unknown => Predicate.isFunction(value));
const HostObject = <const Fields extends Schema.Struct.Fields, Kind extends object = object>(fields: Fields, kind?: Predicate.Refinement<object, Kind>) => {
    const members = Schema.Struct(fields);
    return Schema.declare(
        (value: unknown): value is Kind & typeof members.Type =>
            Predicate.isObjectKeyword(value) &&
            (kind === undefined || kind(value)) &&
            Schema.is(members)(
                Record.fromIterableWith(
                    Array.filter(Struct.keys(fields), (key) => Reflect.has(value, key)),
                    (key) => [key, Reflect.get(value, key)],
                ),
            ),
    );
};
const Raised = Schema.Struct({ message: Schema.String, number: Schema.optionalKey(Schema.Int) }).annotate({ description: 'Message and error number of a value a host throws or answers' });

// --- [ERRORS] --------------------------------------------------------------------------

class HostError extends Schema.TaggedError<HostError, { readonly brand: unique symbol }>()('HostError', {
    reason: Schema.TaggedUnion({
        Refused: {},
        Unavailable: {},
        Cancelled: {},
        Thrown: { line: Schema.OptionFromOptionalKey(Schema.Int.annotate({ description: 'Body line that threw' })) },
    }),
    subject: Schema.String,
    number: Schema.OptionFromOptionalKey(Schema.Int.annotate({ description: 'Error number the host attaches to what it threw' })),
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: HostError['reason'], subject: string) => (cause?: unknown) => {
        const raised = Schema.decodeUnknownOption(Raised)(cause);
        const number = Option.flatMapNullishOr(raised, Struct.get('number'));
        const detail = cause === undefined ? [] : [Predicate.isError(cause) ? Formatter.format(cause) : Option.match(raised, { onNone: () => Formatter.format(cause), onSome: Struct.get('message') })];
        const stated = HostError.fields.reason.matchOrElse(reason, { Thrown: ({ line }) => [...Option.toArray(line).map((at) => `line ${at}`), subject].join(': ') }, ({ _tag }) => [`${subject} ${String.toLowerCase(_tag)}`, ...detail].join(': '));
        const message = Option.match(number, { onNone: () => stated, onSome: (code) => `${stated} (error ${code})` });
        return HostError.make({ reason, subject, number, ...(cause === undefined ? {} : { cause }), message });
    };
    static readonly refused = (subject: string) => HostError.of({ _tag: 'Refused' }, subject);
    static readonly thrown = (subject: string, line: Option.Option<number>) => HostError.of({ _tag: 'Thrown', line }, subject);
    override readonly [ErrorReporter.severity]: LogLevel.Severity = this.reason._tag === 'Unavailable' ? 'Warn' : 'Info';
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Callable, HostError, HostObject };
