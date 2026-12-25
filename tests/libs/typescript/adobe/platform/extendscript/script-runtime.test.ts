import { assert, describe, it } from '@effect/vitest';
import { CompiledScript } from '@rasm/extendscript/compiled-script';
import { ScriptRuntime } from '@rasm/extendscript/script-runtime.es5';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Arbitrary, Effect, flow, Option, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const SUBJECT = 'layer name';

// --- [TYPES] ---------------------------------------------------------------------------

const Scalar = Schema.Union([Schema.Finite, Schema.String, Schema.Boolean, Schema.Null]);
const Json = Schema.fromJsonString(Schema.Unknown);
const Refusal = Schema.fromJsonString(Schema.Struct({ _tag: Schema.Literals(['IllegalArgument', 'Thrown']), message: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReply = flow(encodeURIComponent, new CompiledScript({ label: SUBJECT, program: { text: '', line: Option.some }, source: { text: '', line: Option.some } }).decode(Schema.Json));
const throwError = (error: unknown) => (): never => {
    throw error;
};

// --- [FIXTURES] ------------------------------------------------------------------------

const PREFERENCES = ['userInteractionLevel', 'measurementUnit', 'enableRedraw', 'locale'] as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe(ScriptRuntime.reply, () => {
    it.prop('answers every JSON value as printable ASCII preserving its payload', { value: Schema.Json.pipe(Arbitrary.schema, Arbitrary.map(flow(Schema.encodeSync(Json), Schema.decodeSync(Json)))) }, ({ value }) => {
        const text = ScriptRuntime.reply(() => value);
        assert.match(text, /^[ -~]*$/v);
        assert.deepStrictEqual(Schema.decodeSync(Json)(text), { _tag: 'Value', value });
    });

    it.for<{ readonly subject: string; readonly value: unknown; readonly expected: string }>([
        { subject: 'undefined top-level value', value: undefined, expected: '{"_tag":"Value"}' },
        { subject: 'Unicode, quotes, newline and backslash', value: 'é🌈"\n\\', expected: String.raw`{"_tag":"Value","value":"\u00e9\ud83c\udf08\u0022\u000a\u005c"}` },
    ] as const)('answers $subject with the wire representation', ({ value, expected }) => {
        assert.strictEqual(
            ScriptRuntime.reply(() => value),
            expected,
        );
    });

    it.effect.each([
        { subject: 'line it threw on as Thrown at that line, its error number typed', error: { message: 'No such element', number: 1302, line: 3, lineNumber: 17 }, expected: { reason: { _tag: 'Thrown', line: Option.some(3) }, subject: `${SUBJECT}: No such element`, number: Option.some(1302) } },
        { subject: 'invalid line with a valid lineNumber fallback', error: { message: 'No such element', number: Number.POSITIVE_INFINITY, line: 0.5, lineNumber: 17 }, expected: { reason: { _tag: 'Thrown', line: Option.some(17) }, subject: `${SUBJECT}: No such element`, number: Option.none() } },
        { subject: 'throw holding no line as Thrown at none', error: { message: 'Target is locked', line: Number.MAX_SAFE_INTEGER + 1 }, expected: { reason: { _tag: 'Thrown', line: Option.none() }, subject: `${SUBJECT}: Target is locked`, number: Option.none() } },
    ] as const)(
        'answers $subject',
        Effect.fnUntraced(function* ({ error, expected }) {
            const failure = yield* Effect.flip(decodeReply(ScriptRuntime.reply(throwError(error))));
            assert.instanceOf(failure, ObjectModelError);
            assert.deepStrictEqual(Struct.pick(failure, ['reason', 'subject', 'number']), expected);
        }),
    );

    it.effect(
        'answers an illegal host argument as ObjectModelError Invalid with the argument message',
        Effect.fnUntraced(function* () {
            const failure = yield* Effect.flip(decodeReply(ScriptRuntime.reply(throwError({ _tag: 'IllegalArgument', message: 'Expected Unit, got String' }))));
            assert.instanceOf(failure, ObjectModelError);
            assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Invalid' }, 'Expected Unit, got String']);
        }),
    );

    it('answers an illegal argument whose message is no text as Thrown', () => {
        assert.deepStrictEqual(Schema.decodeSync(Refusal)(ScriptRuntime.reply(throwError({ _tag: 'IllegalArgument', message: 7 }))), { _tag: 'Thrown', message: '7' });
    });
});

describe(ScriptRuntime.preserve, () => {
    it('rejects every refused write, including inherited and nested ones, without running the body or leaving a partial update', () => {
        const nested = Object.defineProperty({ width: 2, locked: 7 }, 'locked', { enumerable: true, value: 7, writable: false });
        const prototype = Object.defineProperty({}, 'inherited', { value: 9, writable: false });
        const target = Object.defineProperties({ margin: 0, nested }, { frozen: { enumerable: true, get: () => 6 }, setter: { enumerable: true, get: () => 8, set: throwError(new Error('host blocked write')) } });
        Object.setPrototypeOf(target, prototype);
        const patch = Object.defineProperty({ margin: 4, nested: { width: 3, locked: 8 }, frozen: 2, setter: 3, inherited: 5 }, '__proto__', { enumerable: true, value: { polluted: true } });
        const reply = ScriptRuntime.reply(() => ScriptRuntime.preserve(target, patch, throwError(new Error('Body ran'))));

        const refusal = Schema.decodeSync(Refusal)(reply);
        assert.strictEqual(refusal._tag, 'IllegalArgument');
        assert.sameMembers(
            [...refusal.message.matchAll(/(?<![\w.])(?<path>[\w.]+): /gv)].map(({ groups }) => groups?.['path']),
            ['nested.locked', 'frozen', 'setter', 'inherited', '__proto__'],
        );
        assert.strictEqual(target.margin, 0);
        assert.strictEqual(target.nested, nested);
        assert.deepStrictEqual(nested, { width: 2, locked: 7 });
        assert.strictEqual(Object.getPrototypeOf(target), prototype);
        assert.isUndefined(Object.getOwnPropertyDescriptor(target, 'inherited'));
    });

    it('merges nested records without replacing their identity, replaces arrays and skips explicitly undefined values', () => {
        const bounds = { depth: 3, height: 12 };
        const items = [1, 2, 3];
        const target = { bounds, items, mode: 'original' };
        const valuesInBody = ScriptRuntime.preserve(target, { bounds: { depth: undefined, height: 16 }, items: [9], mode: undefined }, () => {
            assert.strictEqual(target.bounds, bounds);
            return { bounds: { ...target.bounds }, items: target.items, mode: target.mode };
        });
        assert.deepStrictEqual(valuesInBody, { bounds: { depth: 3, height: 16 }, items: [9], mode: 'original' });
        assert.deepStrictEqual(target, { bounds: { depth: 3, height: 12 }, items: [1, 2, 3], mode: 'original' });
        assert.strictEqual(target.items, items);
    });

    it('assigns an object of a host class whole in place of merging its fields', () => {
        class Swatch {
            readonly tint: number;
            constructor(tint: number) {
                this.tint = tint;
            }
        }
        const ink = new Swatch(80);
        const paper = new Swatch(5);
        const target = { fill: ink };
        assert.strictEqual(
            ScriptRuntime.preserve(target, { fill: paper }, () => target.fill),
            paper,
        );
        assert.deepStrictEqual([target.fill === ink, ink.tint], [true, 80]);
    });

    it.prop('holds any subset of preferences while the body runs, then restores each on return and throw', { initial: Schema.Struct(Struct.Record(PREFERENCES, Scalar)), values: Schema.Struct(Struct.Record(PREFERENCES, Schema.optionalKey(Scalar))) }, ({ initial, values }) => {
        const target = { ...initial };
        assert.deepStrictEqual(
            ScriptRuntime.preserve(target, values, () => ({ ...target })),
            { ...initial, ...values },
        );
        assert.deepStrictEqual(target, initial);
        const error = new Error('Body failed');
        assert.throws(() => ScriptRuntime.preserve(target, values, throwError(error)), error);
        assert.deepStrictEqual(target, initial);
    });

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
            ScriptRuntime.preserve(target, { mode: 'temporary', size: 9 }, () => target.size),
            9,
        );
        assert.deepStrictEqual([target.mode, target.size], ['original', 4]);
    });

    it.each([
        { subject: 'answers a restoration it could not finish after the body returned as thrown', body: () => 7, message: Option.none() },
        { subject: 'answers the body failure over a restoration that also failed', body: throwError(new Error('original body failure')), message: Option.some('original body failure') },
    ])('$subject, restoring every other setting', ({ body, message }) => {
        const target = { a: 1, b: 2 };
        const reply = ScriptRuntime.reply(() =>
            ScriptRuntime.preserve(target, { a: 3, b: 4 }, () => {
                Object.defineProperty(target, 'b', { writable: false });
                return body();
            }),
        );
        const refusal = Schema.decodeSync(Refusal)(reply);
        assert.strictEqual(refusal._tag, 'Thrown');
        assert.isTrue(Option.match(message, { onNone: () => true, onSome: (expected) => expected === refusal.message }));
        assert.deepStrictEqual(target, { a: 1, b: 4 });
    });
});
