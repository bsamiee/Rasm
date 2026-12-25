import { ReasonError } from '@rasm/errors/reason';
import { Effect, Option, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class ObjectModelError extends ReasonError.tagged<ObjectModelError>()(
    'ObjectModelError',
    { Invalid: {}, Refused: {}, Unavailable: {}, Cancelled: {}, Thrown: { line: Schema.OptionFromOptionalKey(Schema.Int) } },
    { severity: { Invalid: 'Info', Refused: 'Info', Unavailable: 'Warn', Cancelled: 'Info', Thrown: 'Info' }, fields: { number: Schema.OptionFromOptionalKey(Schema.Int).pipe(Schema.withConstructorDefault(Effect.succeedNone)) } },
) {
    static readonly #numbered = Schema.decodeUnknownOption(Schema.Struct({ number: Schema.Int }));
    static override readonly of = (reason: ObjectModelError['reason'], subject: string, cause?: unknown) => super.of(reason, subject, cause, { number: Option.map(ObjectModelError.#numbered(cause), Struct.get('number')) });
    static override readonly format = (reason: ObjectModelError['reason'], subject: string, _describe?: unknown, { number = Option.none() }: Partial<Pick<ObjectModelError, 'number'>> = {}) => `${super.format(reason, subject)}${Option.match(number, { onNone: () => '', onSome: (code) => ` (error ${code})` })}`;

    static readonly invalid = (subject: string) => ObjectModelError.from({ _tag: 'Invalid' }, subject);
    static readonly refused = (subject: string) => ObjectModelError.from({ _tag: 'Refused' }, subject);
    static readonly unavailable = (subject: string) => ObjectModelError.from({ _tag: 'Unavailable' }, subject);
    static readonly thrown = (subject: string, line: Option.Option<number>) => ObjectModelError.from({ _tag: 'Thrown', line }, subject);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectModelError };
