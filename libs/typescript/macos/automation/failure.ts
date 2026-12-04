import { Unmatched } from '@rasm/search/unmatched';
import { Schema, SchemaGetter, SchemaTransformation, String } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Reason = Schema.Literals([
    'privacy',
    'alreadyRunning',
    'outsideClaim',
    'quarantined',
    'unanswered',
    'unansweredMayHaveRun',
    'notOpen',
    'disabled',
    'secureField',
    'readBack',
    'noChangeSeen',
    'refused',
    'undelivered',
    'systemShortcut',
    'frontElsewhere',
    'keyFocusElsewhere',
    'covered',
    'closedToCapture',
    'invalidValue',
    'pastReplyDeadline',
    'frontListHeld',
    'outsideWindow',
    'absent',
    'noBackingStore',
    'spansDisplays',
    'outsideDisplays',
    'noEncoder',
    'notOnConsole',
    'screenLocked',
    'displayAsleep',
    'accessibility',
    'windowServer',
    'event',
    'process',
    'attempts',
    'system',
    'foundation',
    'cancelled',
    'unmatched',
]);
const stated = (subject: string, reason: string, values: readonly string[]) => [subject, String.noCase()(reason), values.join(', ')].filter(String.isNonEmpty).join(' ');

// --- [ERRORS] --------------------------------------------------------------------------

class ApplicationFailure extends Schema.TaggedError<ApplicationFailure, { readonly brand: unique symbol }>()('ApplicationFailure', {
    subject: Schema.String,
    reason: Reason,
    values: Schema.Array(Schema.String),
    message: Schema.String,
}) {
    static readonly Reason = Reason;
    static readonly of = (reason: typeof Reason.Type, subject: string, values: readonly string[] = []) => ApplicationFailure.make({ subject, reason, values, message: stated(subject, reason, values) });
    static readonly Stated: Schema.Codec<ApplicationFailure, { readonly subject: string; readonly reason: typeof Reason.Type; readonly values: readonly string[] }> = Schema.Struct({
        subject: Schema.String,
        reason: Reason,
        values: Schema.Array(Schema.String),
    }).pipe(Schema.decodeTo(Schema.instanceOf(ApplicationFailure), SchemaTransformation.transform({ decode: ({ reason, subject, values }) => ApplicationFailure.of(reason, subject, values), encode: ({ reason, subject, values }) => ({ reason, subject, values }) })));
    static readonly Module: Schema.Codec<string, unknown> = Schema.Struct({ subject: Schema.String, reason: Schema.String, values: Schema.Array(Schema.String) }).pipe(
        Schema.decodeTo(Schema.String, { decode: SchemaGetter.transform(({ reason, subject, values }) => stated(subject, reason, values)), encode: SchemaGetter.forbiddenEncoding }),
    );
    static readonly Thrown: Schema.Codec<Unmatched | ApplicationFailure | Error, unknown> = Schema.Union([Unmatched, ApplicationFailure.Stated, Schema.ErrorInstance()]);
    static readonly read = <A extends Schema.Top>(value: A): Schema.Result<A, typeof ApplicationFailure.Thrown> => Schema.Result(value, ApplicationFailure.Thrown);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationFailure };
