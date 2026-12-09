import { assert, describe, it } from '@effect/vitest';
import { Completion } from '@rasm/extendscript/completion';
import { ExtendScriptHost } from '@rasm/extendscript/host.es5';
import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { Arbitrary, Cause, Effect, flow, Formatter, Option, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBJECT = 'layer name';
const PREFERENCES = ['userInteractionLevel', 'measurementUnit', 'enableRedraw', 'locale'] as const;
const READ_ONLY: PropertyDescriptor = {
    enumerable: true,
    set: () => {
        throw new Error('Property is read-only');
    },
};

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
        'answers every JSON value as printable ASCII that JSON.parse reads back as JSON.stringify writes it',
        { value: Schema.Json.pipe(Arbitrary.schema, Arbitrary.map(structuredClone)) },
        ({ value }) => {
            const text = ExtendScriptHost.reply(() => value);
            assert.match(text, /^[ -~]*$/u);
            assert.deepStrictEqual(Schema.decodeSync(Json)(text), Schema.decodeSync(Json)(Formatter.formatJson({ _tag: 'Value', value })));
        },
        { arbitrary: { seed: 2026 } },
    );

    it('answers a record holding a constructor key as that record', () => {
        assert.strictEqual(
            ExtendScriptHost.reply(() => ({ constructor: 'Swatch', tint: 40 })),
            '{"_tag":"Value","value":{"constructor":"Swatch","tint":40}}',
        );
    });

    it('answers a non-finite number and an undefined item as the null JSON.stringify writes', () => {
        const value = [Number.NaN, Number.POSITIVE_INFINITY, undefined, { at: Number.NEGATIVE_INFINITY }];
        assert.strictEqual(
            ExtendScriptHost.reply(() => value),
            Formatter.formatJson({ _tag: 'Value', value }),
        );
    });

    it.effect.each([
        {
            named: 'line it threw on as Thrown at that line, its error number typed',
            error: { message: 'No such element', number: 1302, line: 3 },
            expected: { reason: { _tag: 'Thrown', line: Option.some(3) }, subject: `${SUBJECT}: No such element`, number: Option.some(1302) },
            message: `${SUBJECT}: No such element: thrown (3) (error 1302)`,
        },
        { named: 'throw holding no line as Refused', error: { message: 'Target is locked' }, expected: { reason: { _tag: 'Refused' }, subject: SUBJECT, number: Option.none() }, message: `${SUBJECT}: refused` },
    ] as const)('answers $named', ({ error, expected, message }) =>
        Effect.gen(function* () {
            const failed = yield* Effect.flip(answered(ExtendScriptHost.reply(raising(error))));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([Struct.pick(failed, ['reason', 'subject', 'number']), failed.message], [expected, message]);
        }),
    );

    it.effect(
        'answers argument host refused as ObjectModelError Invalid with its subject and message',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(answered(ExtendScriptHost.reply(raising({ _tag: 'IllegalArgument', message: 'Expected Unit, got String' }))));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason, failed.subject, failed.message], [{ _tag: 'Invalid' }, 'Expected Unit, got String', 'Expected Unit, got String: invalid']);
        }),
    );

    it.effect(
        'answers failed lookup as SearchError with its reason, subject, query, and candidates',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(answered(ExtendScriptHost.reply(raising({ _tag: 'SearchError', reason: { _tag: 'Ambiguous' }, subject: 'layer', query: '/layer[@name="Ink"]', candidates: ['Art', 'Guides'] }))));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual(Struct.pick(failed, ['reason', 'subject', 'query', 'candidates']), { reason: { _tag: 'Ambiguous' }, subject: 'layer', query: Option.some('/layer[@name="Ink"]'), candidates: ['Art', 'Guides'] });
            assert.strictEqual(failed.message, 'Multiple layer matching /layer[@name="Ink"], candidates: Art and Guides');
        }),
    );
});

describe(ExtendScriptHost.preserve, () => {
    it.effect(
        'refuses once naming every key the host refused, into nested records too, runs no body, and leaves every value as it held',
        Effect.fnUntraced(function* () {
            const held: Record<string, unknown> = Object.defineProperties({ kept: 0, nested: { depth: 1, width: 2 } }, { locked: READ_ONLY, frozen: READ_ONLY });
            const { cause } = yield* Effect.flip(Effect.try({ try: () => ExtendScriptHost.preserve(held, { kept: 4, locked: 1, nested: { width: 3 }, frozen: 2 }, raising(new Error('Body ran'))), catch: (error) => new Cause.UnknownError(error) }));
            const { message } = yield* Schema.decodeUnknownEffect(Completion.cases.IllegalArgument)(cause);
            assert.include(message, 'locked');
            assert.include(message, 'frozen');
            assert.deepStrictEqual([held['kept'], held['nested']], [0, { depth: 1, width: 2 }]);
        }),
    );

    it.prop(
        'holds any subset of preferences, empty one included, while body runs, then restores each to value it held, after throwing body too',
        { held: Schema.Struct(Struct.Record(PREFERENCES, Scalar)), values: Schema.Struct(Struct.Record(PREFERENCES, Schema.optionalKey(Scalar))) },
        ({ held, values }) => {
            const target = { ...held };
            assert.deepStrictEqual(
                ExtendScriptHost.preserve(target, values, () => ({ ...target })),
                { ...held, ...values },
            );
            assert.throws(() => {
                ExtendScriptHost.preserve(target, values, raising(new Error('Body failed')));
            }, 'Body failed');
            assert.deepStrictEqual(target, held);
        },
        { arbitrary: { seed: 2026 } },
    );
});
