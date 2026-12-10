import { assert, describe, it } from '@effect/vitest';
import { Completion } from '@rasm/extendscript/completion';
import { ExtendScriptHost } from '@rasm/extendscript/host.es5';
import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { Arbitrary, Effect, flow, Option, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBJECT = 'layer name';
const PREFERENCES = ['userInteractionLevel', 'measurementUnit', 'enableRedraw', 'locale'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Scalar = Schema.Union([Schema.Finite, Schema.String, Schema.Boolean, Schema.Null]);
const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const answered = flow(Schema.decodeEffect(Completion.Json), Effect.flatMap(Completion.decode(Schema.Json, SUBJECT)));
const raising = (error: unknown) => (): never => {
    throw error;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(ExtendScriptHost.reply, () => {
    it.prop(
        'answers every JSON value as printable ASCII preserving its payload',
        { value: Schema.Json.pipe(Arbitrary.schema, Arbitrary.map(structuredClone)) },
        ({ value }) => {
            const text = ExtendScriptHost.reply(() => value);
            assert.match(text, /^[ -~]*$/u);
            assert.deepStrictEqual(Schema.decodeSync(Json)(text), { _tag: 'Value', value });
        },
        { arbitrary: { seed: 2026 } },
    );

    it.for<{ readonly named: string; readonly value: unknown; readonly expected: string }>([
        { named: 'constructor key', value: { constructor: 'Swatch', tint: 40 }, expected: '{"_tag":"Value","value":{"constructor":"Swatch","tint":40}}' },
        { named: 'non-finite numbers and undefined array items', value: [Number.NaN, Number.POSITIVE_INFINITY, undefined, { at: Number.NEGATIVE_INFINITY }], expected: '{"_tag":"Value","value":[null,null,null,{"at":null}]}' },
        { named: 'undefined object fields', value: { absent: undefined, kept: 0 }, expected: '{"_tag":"Value","value":{"kept":0}}' },
        { named: 'undefined top-level value', value: undefined, expected: '{"_tag":"Value"}' },
        { named: 'Unicode, quotes, newline and backslash', value: 'é🌈"\n\\', expected: String.raw`{"_tag":"Value","value":"\u00e9\ud83c\udf08\u0022\u000a\u005c"}` },
    ] as const)('answers $named with the wire representation', ({ value, expected }) => {
        assert.strictEqual(
            ExtendScriptHost.reply(() => value),
            expected,
        );
    });

    it.effect.each([
        {
            named: 'line it threw on as Thrown at that line, its error number typed',
            error: { message: 'No such element', number: 1302, line: 3, lineNumber: 17 },
            expected: { reason: { _tag: 'Thrown', line: Option.some(3) }, subject: `${SUBJECT}: No such element`, number: Option.some(1302) },
            message: `${SUBJECT}: No such element: thrown (3) (error 1302)`,
        },
        {
            named: 'invalid line with a valid lineNumber fallback',
            error: { message: 'No such element', number: Number.POSITIVE_INFINITY, line: 0.5, lineNumber: 17 },
            expected: { reason: { _tag: 'Thrown', line: Option.some(17) }, subject: `${SUBJECT}: No such element`, number: Option.none() },
            message: `${SUBJECT}: No such element: thrown (17)`,
        },
        { named: 'throw holding no line as Refused', error: { message: 'Target is locked', line: Number.MAX_SAFE_INTEGER + 1 }, expected: { reason: { _tag: 'Refused' }, subject: SUBJECT, number: Option.none() }, message: `${SUBJECT}: refused` },
    ] as const)('answers $named', ({ error, expected, message }) =>
        Effect.gen(function* () {
            const failed = yield* Effect.flip(answered(ExtendScriptHost.reply(raising(error))));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([Struct.pick(failed, ['reason', 'subject', 'number']), failed.message], [expected, message]);
        }),
    );

    it.effect(
        'answers an illegal host argument as ObjectModelError Invalid with the argument message',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(answered(ExtendScriptHost.reply(raising({ _tag: 'IllegalArgument', message: 'Expected Unit, got String' }))));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason, failed.subject, failed.message], [{ _tag: 'Invalid' }, 'Expected Unit, got String', 'Expected Unit, got String: invalid']);
        }),
    );

    it.effect.each([
        { reason: { _tag: 'Ambiguous' }, candidates: ['Art', 'Guides'], query: 'Ink', expectedReason: 'Ambiguous' },
        { reason: undefined, candidates: [], query: undefined, expectedReason: 'Missing' },
    ] as const)(
        'answers a $expectedReason lookup error preserving candidates and optional query',
        Effect.fnUntraced(function* ({ reason, candidates, query, expectedReason }) {
            const failed = yield* Effect.flip(answered(ExtendScriptHost.reply(raising({ _tag: 'SearchError', reason, subject: 'layer', query, candidates }))));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual(Struct.pick(failed, ['reason', 'subject', 'query', 'candidates']), { reason: { _tag: expectedReason }, subject: 'layer', query: Option.fromUndefinedOr(query), candidates });
        }),
    );

    it.each([
        { named: 'non-string argument message', error: { _tag: 'IllegalArgument', message: 7 }, expected: '{"_tag":"Thrown","message":"7"}' },
        { named: 'unrecognized search reason', error: { _tag: 'SearchError', reason: { _tag: 'Unavailable' }, subject: 'layer', candidates: [], message: 'bad reason' }, expected: '{"_tag":"Thrown","message":"bad reason"}' },
        { named: 'non-string candidate', error: { _tag: 'SearchError', subject: 'layer', candidates: ['Art', 4], message: 'bad candidates' }, expected: '{"_tag":"Thrown","message":"bad candidates"}' },
        { named: 'non-array candidates', error: { _tag: 'SearchError', subject: 'layer', candidates: 'Art', message: 'bad array' }, expected: '{"_tag":"Thrown","message":"bad array"}' },
        { named: 'non-string subject', error: { _tag: 'SearchError', subject: 4, candidates: [], message: 'bad subject' }, expected: '{"_tag":"Thrown","message":"bad subject"}' },
        { named: 'non-string query', error: { _tag: 'SearchError', subject: 'layer', candidates: [], query: 4, message: 'bad query' }, expected: '{"_tag":"Thrown","message":"bad query"}' },
    ])('treats an invalid structural error with $named as Thrown', ({ error, expected }) => {
        assert.strictEqual(ExtendScriptHost.reply(raising(error)), expected);
    });
});

describe(Completion.UriComponent, () => {
    it.effect(
        'decodes an escaped envelope containing a literal plus and slash, and encodes it without query semantics',
        Effect.fnUntraced(function* () {
            const encoded = '%7B%22_tag%22%3A%22Value%22%2C%22value%22%3A%22a%2Bb%2F%C3%A9%22%7D';
            const completion = yield* Schema.decodeEffect(Completion.UriComponent)(encoded);
            assert.strictEqual(yield* Completion.decode(Schema.String, SUBJECT)(completion), 'a+b/é');
            assert.strictEqual(yield* Schema.encodeEffect(Completion.UriComponent)(completion), encoded);
        }),
    );

    it.effect.each(['%ZZ', '%7B%22_tag%22%3A%22Missing%22%7D'])(
        'rejects malformed URI or completion %s',
        Effect.fnUntraced(function* (value) {
            assert.instanceOf(yield* Effect.flip(Schema.decodeEffect(Completion.UriComponent)(value)), Schema.SchemaError);
        }),
    );

    it.effect(
        'rejects a successful wire payload that does not satisfy the requested result type',
        Effect.fnUntraced(function* () {
            const value = yield* Schema.decodeEffect(Completion.Json)('{"_tag":"Value","value":7}');
            assert.instanceOf(yield* Effect.flip(Completion.decode(Schema.String, SUBJECT)(value)), Schema.SchemaError);
        }),
    );
});

describe(ExtendScriptHost.preserve, () => {
    it('rejects every refused write, including inherited and nested ones, without running the body or leaving a partial update', () => {
        const nested = Object.defineProperty({ width: 2, locked: 7 }, 'locked', { enumerable: true, value: 7, writable: false });
        const prototype = Object.defineProperty({}, 'inherited', { value: 9, writable: false });
        const held = Object.defineProperties(
            { kept: 0, nested },
            {
                frozen: { enumerable: true, get: () => 6 },
                setter: { enumerable: true, get: () => 8, set: raising(new Error('host blocked write')) },
            },
        );
        Object.setPrototypeOf(held, prototype);
        const patch = Object.defineProperty({ kept: 4, nested: { width: 3, locked: 8 }, frozen: 2, setter: 3, inherited: 5 }, '__proto__', { enumerable: true, value: { polluted: true } });
        const reply = ExtendScriptHost.reply(() => ExtendScriptHost.preserve(held, patch, raising(new Error('Body ran'))));

        assert.deepStrictEqual(Schema.decodeSync(Json)(reply), {
            _tag: 'IllegalArgument',
            message: '[object Object] refused nested.locked: property is read-only, frozen: property is read-only, setter: host blocked write, inherited: property is read-only, __proto__: forbidden property',
        });
        assert.strictEqual(held.kept, 0);
        assert.strictEqual(held.nested, nested);
        assert.deepStrictEqual(nested, { width: 2, locked: 7 });
        assert.strictEqual(Object.getPrototypeOf(held), prototype);
        assert.isUndefined(Object.getOwnPropertyDescriptor(held, 'inherited'));
    });

    it('merges nested records without replacing their identity, replaces arrays and skips explicitly undefined values', () => {
        const bounds = { depth: 3, height: 12 };
        const items = [1, 2, 3];
        const target = { bounds, items, mode: 'original' };
        const during = ExtendScriptHost.preserve(target, { bounds: { depth: undefined, height: 16 }, items: [9], mode: undefined }, () => {
            assert.strictEqual(target.bounds, bounds);
            return { bounds: { ...target.bounds }, items: target.items, mode: target.mode };
        });
        assert.deepStrictEqual(during, { bounds: { depth: 3, height: 16 }, items: [9], mode: 'original' });
        assert.deepStrictEqual(target, { bounds: { depth: 3, height: 12 }, items: [1, 2, 3], mode: 'original' });
        assert.strictEqual(target.items, items);
    });

    it.prop(
        'holds any subset of preferences while the body runs, then restores each on return and throw',
        { held: Schema.Struct(Struct.Record(PREFERENCES, Scalar)), values: Schema.Struct(Struct.Record(PREFERENCES, Schema.optionalKey(Scalar))) },
        ({ held, values }) => {
            const target = { ...held };
            assert.deepStrictEqual(
                ExtendScriptHost.preserve(target, values, () => ({ ...target })),
                { ...held, ...values },
            );
            assert.deepStrictEqual(target, held);
            const thrown = new Error('Body failed');
            assert.throws(() => ExtendScriptHost.preserve(target, values, raising(thrown)), thrown);
            assert.deepStrictEqual(target, held);
        },
        { arbitrary: { seed: 2026 } },
    );

    it('restores dependent settings in reverse order', () => {
        const target = {
            mode: 'original',
            count: 4,
            get size() {
                return this.count;
            },
            set size(value: number) {
                assert.strictEqual(this.mode, 'temporary');
                this.count = value;
            },
        };
        assert.strictEqual(
            ExtendScriptHost.preserve(target, { mode: 'temporary', size: 9 }, () => target.size),
            9,
        );
        assert.deepStrictEqual([target.mode, target.size], ['original', 4]);
    });

    it.each([
        { named: 'reports a failed post-body restoration', body: () => 7, expected: '{"_tag":"Thrown","message":"[object Object] refused b: property is read-only"}' },
        { named: 'prioritizes the body failure when restoration also fails', body: raising(new Error('original body failure')), expected: '{"_tag":"Thrown","message":"original body failure"}' },
    ])('$named but restores other settings', ({ body, expected }) => {
        const target = { a: 1, b: 2 };
        const reply = ExtendScriptHost.reply(() =>
            ExtendScriptHost.preserve(target, { a: 3, b: 4 }, () => {
                Object.defineProperty(target, 'b', { writable: false });
                return body();
            }),
        );
        assert.strictEqual(reply, expected);
        assert.deepStrictEqual(target, { a: 1, b: 4 });
    });
});
