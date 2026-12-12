import { assert, it } from '@effect/vitest';
import { ReasonError } from '@rasm/errors/reason';
import { ByteSize, Duration, Match, Option, Predicate } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    {
        name: 'formats a zero-field reason as bare summary',
        reason: { _tag: 'NotFound' },
        subject: 'asset',
        expected: 'asset: not found',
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

it('keeps a supplied cause, null included, and omits an absent one', () => {
    const underlying = new Error('disk full');
    const missing = ReasonError.from({ _tag: 'NotFound' }, 'doc');
    assert.strictEqual(missing().message, 'doc: not found');
    assert.strictEqual(missing(underlying).cause, underlying);
    assert.isNull(missing(null).cause);
    assert.notProperty(missing(), 'cause');
});

it('derives OTel primitive attributes with all-or-nothing array rule and outer subject/reason precedence', () => {
    const reason = {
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
    };

    assert.deepStrictEqual(ReasonError.attributes({ subject: 'outer-subject', reason }), {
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
