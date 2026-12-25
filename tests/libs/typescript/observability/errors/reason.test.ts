import { assert, it } from '@effect/vitest';
import { ReasonError } from '@rasm/errors/reason';
import { ByteSize, Cause, Duration, Effect, ErrorReporter, Match, Option, Queue, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class UploadError extends ReasonError.tagged<UploadError>()(
    'UploadError',
    { Cancelled: {}, SizeExceeded: { byteLimit: Schema.Int, partCount: Schema.Int }, Rejected: { detail: Schema.Unknown, hint: Schema.Unknown }, Refused: { subject: Schema.String, reason: Schema.String } },
    {
        severity: { Cancelled: 'Info', Rejected: 'Warn' },
        describe: (value) =>
            Match.value(value).pipe(
                Match.when('password', () => ''),
                Match.when(Match.instanceOf(URL), ({ host }) => host),
                Match.orElse(() => undefined),
            ),
    },
) {}

class CommandError extends ReasonError.tagged<CommandError>()('CommandError', { Exited: { code: Schema.Int } }, { fields: { output: Schema.String, folder: Schema.optional(Schema.String) } }) {}
class StoreError extends ReasonError.tagged<StoreError>()('StoreError', { NotFound: {} }, { severity: { NotFound: 'Warn' }, fields: { key: Schema.optional(Schema.String) } }) {
    static override readonly format = (_: StoreError['reason'], subject: string, _describe: unknown, { key }: Partial<Pick<StoreError, 'key'>> = {}) => (key === undefined ? `nothing to ${subject}` : `nothing to ${subject} at ${key}`);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const reported = Effect.fnUntraced(function* (error: ReasonError) {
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

it.prop('words and reports a negative amount by its digits, alone, held or listed', { amount: Schema.BigInt.check(Schema.isLessThanBigInt(0n)) }, ({ amount }) => {
    const error = UploadError.of({ _tag: 'Rejected', detail: Option.some(amount), hint: [amount] }, 'photo');
    assert.deepStrictEqual({ message: error.message, attributes: error[ErrorReporter.attributes] }, { message: `photo: rejected (detail ${amount}, hint ${amount})`, attributes: { detail: `${amount}`, hint: [`${amount}`], subject: 'photo', reason: 'Rejected' } });
});

it('describes values nested in options and arrays by the rule of the error class, an empty description hiding the value', () => {
    const { message } = UploadError.of({ _tag: 'Rejected', detail: Option.some(new URL('https://example.com/a')), hint: ['password', new URL('https://example.org/b'), 'retry'] }, 'photo');
    assert.strictEqual(message, 'photo: rejected (detail example.com, hint example.org, retry)');
});

it('holds the fields its class shares, words them after those of the reason and reports them', () => {
    const error = CommandError.from({ _tag: 'Exited', code: 2 }, 'git push', { output: 'rejected' })();
    assert.deepInclude(error, { output: 'rejected', message: 'git push: exited (code 2, output rejected)' });
    assert.deepStrictEqual(error[ErrorReporter.attributes], { code: 2, output: 'rejected', subject: 'git push', reason: 'Exited' });
});

it.each([
    { fields: undefined, message: 'nothing to read' },
    { fields: { key: 'report.pdf' }, message: 'nothing to read at report.pdf' },
])('words an error by the format its class states as $message', ({ fields, message }) => {
    assert.strictEqual(StoreError.of({ _tag: 'NotFound' }, 'read', undefined, fields).message, message);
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
    { detail: [Option.some(new URL('https://example.com/a'))], hint: 'password', attributes: { detail: ['example.com'], hint: '' } },
])(
    'reports fields that are primitives, or described as one, or arrays of nothing else, as $attributes',
    Effect.fnUntraced(function* ({ detail, hint, attributes }) {
        const reports = yield* reported(UploadError.of({ _tag: 'Rejected', detail, hint }, 'photo'));
        assert.deepStrictEqual(reports, [{ severity: 'Warn', attributes: { ...attributes, subject: 'photo', reason: 'Rejected' } }]);
    }),
);

it.effect(
    'reports a reason of no stated severity as an error, its subject and reason over fields of the same name',
    Effect.fnUntraced(function* () {
        const reports = yield* reported(UploadError.of({ _tag: 'Refused', subject: 'field subject', reason: 'field reason' }, 'photo'));
        assert.deepStrictEqual(reports, [{ severity: 'Error', attributes: { subject: 'photo', reason: 'Refused' } }]);
    }),
);

it.effect(
    'keeps errors of Info severity from reporters',
    Effect.fnUntraced(function* () {
        assert.deepStrictEqual(yield* reported(UploadError.of({ _tag: 'Cancelled' }, 'photo')), []);
    }),
);
