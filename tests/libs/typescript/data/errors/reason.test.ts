import { assert, it } from '@effect/vitest';
import { ReasonError } from '@rasm/errors/reason';
import { ByteSize, Cause, Duration, Effect, ErrorReporter, Match, Option, Queue, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class UploadError extends ReasonError.tagged<UploadError>()('UploadError', { Cancelled: {}, SizeExceeded: { byteLimit: Schema.Int, partCount: Schema.Int }, Rejected: { detail: Schema.Unknown, hint: Schema.Unknown }, Refused: { subject: Schema.String, reason: Schema.String } }) {
    static override describe(value: unknown) {
        return Match.value(value).pipe(
            Match.when('password', () => ''),
            Match.when(Match.instanceOf(URL), ({ host }) => host),
            Match.orElse(() => undefined),
        );
    }

    override get [ErrorReporter.severity]() {
        return this.reason._tag === 'Cancelled' ? ('Info' as const) : ('Warn' as const);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const reported = Effect.fnUntraced(function* (error: UploadError) {
    const reports = yield* Queue.unbounded<{ readonly severity: string; readonly attributes: Readonly<Record<string, unknown>> }>();
    const reporter = ErrorReporter.make(({ severity, attributes }) => {
        Queue.offerUnsafe(reports, { severity, attributes });
    });
    yield* error.pipe(Cause.fail, ErrorReporter.report, Effect.provide(ErrorReporter.layer([reporter])));
    return yield* Queue.clear(reports);
});

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { reason: { _tag: 'Cancelled' as const }, message: 'photo: cancelled' },
    { reason: { _tag: 'SizeExceeded' as const, byteLimit: 1, partCount: 10 }, message: 'photo: size exceeded (byte limit 1, part count 10)' },
])('words the reason and each of its fields as $message', ({ reason, message }) => {
    assert.strictEqual(UploadError.of(reason, 'photo').message, message);
});

it.each([{ detail: undefined }, { detail: null }, { detail: '' }, { detail: Option.none() }, { detail: [] }, { detail: ['', Option.none(), null] }])('leaves $detail out of the message and the one remaining field unnamed', ({ detail }) => {
    assert.strictEqual(UploadError.of({ _tag: 'Rejected', detail, hint: 'retry' }, 'photo').message, 'photo: rejected (retry)');
});

it.each([
    { detail: 0, hint: false, message: 'photo: rejected (detail 0, hint false)' },
    { detail: Duration.seconds(5), hint: Option.some(ByteSize.fromStringUnsafe('2 KiB')), message: 'photo: rejected (detail 5s, hint 2 KiB)' },
    { detail: ['first', '', Option.some('second'), Option.none()], hint: undefined, message: 'photo: rejected (first, second)' },
    { detail: { status: 1 }, hint: undefined, message: 'photo: rejected ({"status":1})' },
])('renders field values as $message', ({ detail, hint, message }) => {
    assert.strictEqual(UploadError.of({ _tag: 'Rejected', detail, hint }, 'photo').message, message);
});

it('describes values nested in options and arrays by the rule of the error class, an empty description hiding the value', () => {
    const { message } = UploadError.of({ _tag: 'Rejected', detail: Option.some(new URL('https://example.com/a')), hint: ['password', new URL('https://example.org/b'), 'retry'] }, 'photo');
    assert.strictEqual(message, 'photo: rejected (detail example.com, hint example.org, retry)');
});

it.each([new Error('disk full'), null])('keeps the supplied cause %s', (cause) => {
    assert.strictEqual(UploadError.from({ _tag: 'Cancelled' }, 'photo')(cause).cause, cause);
});

it('has no cause property when none was supplied', () => {
    assert.notProperty(UploadError.from({ _tag: 'Cancelled' }, 'photo')(), 'cause');
});

it.effect.each([
    { detail: 0, hint: '', attributes: { detail: 0, hint: '' } },
    { detail: Duration.millis(250), hint: Option.some(ByteSize.fromStringUnsafe('1 KiB')), attributes: { detail: '250ms', hint: '1 KiB' } },
    { detail: Option.none(), hint: { status: 1 }, attributes: {} },
    { detail: [Option.some('first'), 'second'], hint: ['first', Option.none()], attributes: { detail: ['first', 'second'] } },
])(
    'reports fields that are primitives, or arrays of nothing else, as $attributes',
    Effect.fnUntraced(function* ({ detail, hint, attributes }) {
        const reports = yield* reported(UploadError.of({ _tag: 'Rejected', detail, hint }, 'photo'));
        assert.deepStrictEqual(reports, [{ severity: 'Warn', attributes: { ...attributes, subject: 'photo', reason: 'Rejected' } }]);
    }),
);

it.effect(
    'reports the subject and reason of the error over fields of the same name',
    Effect.fnUntraced(function* () {
        const reports = yield* reported(UploadError.of({ _tag: 'Refused', subject: 'field subject', reason: 'field reason' }, 'photo'));
        assert.deepStrictEqual(reports, [{ severity: 'Warn', attributes: { subject: 'photo', reason: 'Refused' } }]);
    }),
);

it.effect(
    'keeps errors of Info severity from reporters',
    Effect.fnUntraced(function* () {
        assert.deepStrictEqual(yield* reported(UploadError.of({ _tag: 'Cancelled' }, 'photo')), []);
    }),
);
