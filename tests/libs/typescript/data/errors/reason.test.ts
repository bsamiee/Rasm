import { assert, it } from '@effect/vitest';
import { ReasonError } from '@rasm/errors/reason';
import { ByteSize, Duration, Effect, Match, Option, Predicate, Schema } from 'effect';
import { TestSchema } from 'effect/testing';

// --- [MODELS] --------------------------------------------------------------------------

class DomainError extends Schema.TaggedError<DomainError, { readonly brand: unique symbol }>()(
    'DomainError',
    ReasonError.fields({
        NotFound: {},
        ExceededLimit: { limit: Schema.Finite },
        Throttled: { retryAfter: Schema.Duration, maxSize: Schema.optionalKey(Schema.Finite) },
    }),
) {}

class WireError extends Schema.TaggedError<WireError, { readonly brand: unique symbol }>()(
    'WireError',
    ReasonError.schemaFields({
        InvalidInput: { detail: Schema.String },
    }),
) {}

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    {
        name: 'formats a zero-field reason as bare summary',
        reason: { _tag: 'NotFound' },
        subject: 'asset',
        expected: 'asset: not found',
    },
    {
        name: 'formats a single rendered field in parentheses without key',
        reason: { _tag: 'ExceededLimit', maxCount: 42 },
        subject: 'queue',
        expected: 'queue: exceeded limit (42)',
    },
    {
        name: 'formats multiple rendered fields as noCase key-value pairs',
        reason: { _tag: 'RangeMismatch', minValue: 1, maxValue: 10 },
        subject: 'slider',
        expected: 'slider: range mismatch (min value 1, max value 10)',
    },
    {
        name: 'suppresses nullish, empty string, None, and empty arrays into bare summary',
        reason: { _tag: 'EmptyState', a: undefined, b: null, c: '', d: Option.none(), e: [], f: ['', Option.none(), null] },
        subject: 'form',
        expected: 'form: empty state',
    },
    {
        name: 'collapses to single-field parenthesized form when other fields suppress',
        reason: { _tag: 'PartialInfo', ignored: Option.none(), empty: '', kept: 'alpha' },
        subject: 'record',
        expected: 'record: partial info (alpha)',
    },
    {
        name: 'preserves zero, false, negative bigint, and non-negative ByteSize bigint',
        reason: { _tag: 'Boundary', count: 0, active: false, delta: -9n, bytes: 9n },
        subject: 'item',
        expected: 'item: boundary (count 0, active false, delta -9, bytes 9 B)',
    },
    {
        name: 'formats Duration, ByteSize, Option.some, and nested arrays',
        reason: {
            _tag: 'TimedOut',
            after: Duration.seconds(5),
            payload: Option.some(ByteSize.fromStringUnsafe('2 KiB')),
            tags: ['primary', '', Option.some('fallback'), Option.none()],
        },
        subject: 'upload',
        expected: 'upload: timed out (after 5s, payload 2 KiB, tags primary, fallback)',
    },
    {
        name: 'formats structured values without flattening their fields into the reason',
        reason: { _tag: 'Complex', detail: { x: 1 } },
        subject: 'item',
        expected: 'item: complex ({"x":1})',
    },
])('$name', ({ reason, subject, expected }) => {
    assert.strictEqual(ReasonError.format(reason, subject), expected);
});

it('applies custom formatValue overrides, empty-string suppression, and fallback recursively', () => {
    const reason = { _tag: 'Checked', hidden: 'secret', id: Option.some(7), items: [1, 'secret', 'ok'] };
    const formatted = ReasonError.format(reason, 'job', (value) =>
        Match.value(value).pipe(
            Match.when('secret', () => ''),
            Match.when(Predicate.isNumber, (number) => `#${number}`),
            Match.orElse(() => undefined),
        ),
    );
    assert.strictEqual(formatted, 'job: checked (id #7, items #1, ok)');
});

it('omits cause key in input when undefined and includes it when supplied', () => {
    const underlying = new Error('disk full');
    assert.deepStrictEqual(ReasonError.input({ _tag: 'NotFound' }, 'doc'), { reason: { _tag: 'NotFound' }, subject: 'doc', message: 'doc: not found' });
    assert.strictEqual(ReasonError.input({ _tag: 'NotFound' }, 'doc', underlying).cause, underlying);
    assert.strictEqual(ReasonError.input({ _tag: 'NotFound' }, 'doc', null).cause, null);
});

it('builds schemaInput without cause and applies custom formatter', () => {
    const built = ReasonError.schemaInput({ _tag: 'InvalidInput', detail: 'bad' }, 'field', (value) =>
        Match.value(value).pipe(
            Match.when(Predicate.isString, (text) => `[${text}]`),
            Match.orElse(() => undefined),
        ),
    );
    assert.deepStrictEqual(built, {
        reason: { _tag: 'InvalidInput', detail: 'bad' },
        subject: 'field',
        message: 'field: invalid input ([bad])',
    });
});

it.effect(
    'validates fields and schemaFields through Schema.TaggedError codecs',
    Effect.fnUntraced(function* () {
        const domainAsserts = new TestSchema.Asserts(DomainError);
        const wireAsserts = new TestSchema.Asserts(WireError);
        const domainNoCause = DomainError.make(ReasonError.input({ _tag: 'ExceededLimit', limit: 3 } as const, 'batch'));
        yield* domainAsserts.encoding().succeedEffect(domainNoCause, { _tag: 'DomainError', reason: { _tag: 'ExceededLimit', limit: 3 }, subject: 'batch', message: 'batch: exceeded limit (3)' });
        yield* domainAsserts.decoding().failEffect({ _tag: 'DomainError', reason: { _tag: 'ExceededLimit' }, subject: 'x', message: 'x' }, 'Missing key\n  at ["reason"]["limit"]');
        yield* domainAsserts.decoding().failEffect({ _tag: 'DomainError', reason: { _tag: 'NotFound' }, subject: 'x', message: 'x', cause: undefined }, 'Expected JSON value\n  at ["cause"]');
        const wireInstance = WireError.make(ReasonError.schemaInput({ _tag: 'InvalidInput', detail: 'empty' } as const, 'title'));
        yield* wireAsserts.encoding().succeedEffect(wireInstance, { _tag: 'WireError', reason: { _tag: 'InvalidInput', detail: 'empty' }, subject: 'title', message: 'title: invalid input (empty)' });
    }),
);

it('derives OTel primitive attributes with all-or-nothing array rule and outer subject/reason precedence', () => {
    const attributes = ReasonError.attributes({
        subject: 'outer-subject',
        reason: {
            _tag: 'RateLimited',
            subject: 'inner-subject',
            reason: 'inner-reason',
            empty: '',
            zero: 0,
            flag: false,
            wait: Duration.millis(250),
            size: ByteSize.fromStringUnsafe('1 KiB'),
            present: Option.some('yes'),
            absent: Option.none(),
            negativeBigInt: -12n,
            ignoredObject: { nested: 1 },
            validArray: ['a', 2, true, Duration.seconds(3), Option.some('b')],
            emptyArray: [],
            mixedArray: ['a', Option.none()],
            objectArray: ['a', { x: 1 }],
        },
    });

    assert.deepStrictEqual(attributes, {
        subject: 'outer-subject',
        reason: 'RateLimited',
        empty: '',
        zero: 0,
        flag: false,
        wait: '250ms',
        size: '1 KiB',
        present: 'yes',
        validArray: ['a', 2, true, '3s', 'b'],
        emptyArray: [],
    });
});
