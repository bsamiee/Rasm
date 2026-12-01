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
    'notText',
    'pastReplyDeadline',
    'frontListHeld',
    'noIdentifier',
    'noPath',
    'noExecutable',
    'noWindow',
    'outsideWindow',
    'noDisplay',
    'absent',
    'noBackingStore',
    'spansDisplays',
    'noImage',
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
    static readonly Stated = Schema.Struct({ subject: Schema.String, reason: Reason, values: Schema.Array(Schema.String) }).pipe(
        Schema.decodeTo(Schema.instanceOf(ApplicationFailure), SchemaTransformation.transform({ decode: ({ reason, subject, values }) => ApplicationFailure.of(reason, subject, values), encode: ({ reason, subject, values }) => ({ reason, subject, values }) })),
    );
    static readonly Module = Schema.Struct({ subject: Schema.String, reason: Schema.String, values: Schema.Array(Schema.String) }).pipe(Schema.decodeTo(Schema.String, { decode: SchemaGetter.transform(({ reason, subject, values }) => stated(subject, reason, values)), encode: SchemaGetter.forbiddenEncoding }));
    static readonly Thrown = Schema.Union([Unmatched, ApplicationFailure.Stated, Schema.ErrorInstance()]);
    static readonly read = <A extends Schema.Top>(value: A) => Schema.Result(value, ApplicationFailure.Thrown);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationFailure };
