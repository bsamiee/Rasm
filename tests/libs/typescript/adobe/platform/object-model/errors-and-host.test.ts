import { assert, describe, it } from '@effect/vitest';
import { Declaration } from '@rasm/object-model/declaration';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { Effect, ErrorReporter, Option, Schema } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INHERITED_METHOD: unknown = Object.create({ toString: () => 'inherited' });
const INHERITED_MEMBER: unknown = Object.create({ active: true });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(ObjectModelError, () => {
    it('reports an unavailable subject above the severity its reporter ignores', () => {
        const error = ObjectModelError.unavailable('printer')();
        assert.strictEqual(error.message, 'printer: unavailable');
        assert.deepStrictEqual(error[ErrorReporter.attributes], { subject: 'printer', reason: 'Unavailable' });
        assert.strictEqual(error[ErrorReporter.severity], 'Warn');
        assert.strictEqual(error[ErrorReporter.ignore], false);
    });

    it('preserves the signed integer from a numbered host exception in reporting and the cause', () => {
        const cause = Object.assign(new Error('cannot write'), { number: -54 });
        const error = ObjectModelError.thrown('write', Option.some(9))(cause);
        assert.strictEqual(error.cause, cause);
        assert.deepStrictEqual(error.number, Option.some(-54));
        assert.strictEqual(error.message, 'write: thrown (9) (error -54)');
        assert.deepStrictEqual(error[ErrorReporter.attributes], { subject: 'write', reason: 'Thrown', line: 9, number: -54 });
    });

    it.each([{ number: '54' }, { number: 2.5 }])('does not promote malformed host number from %j', (cause) => {
        const error = ObjectModelError.refused('save')(cause);
        assert.deepStrictEqual(error.number, Option.none());
        assert.strictEqual(error.message, 'save: refused');
        assert.deepStrictEqual(error[ErrorReporter.attributes], { subject: 'save', reason: 'Refused' });
    });
});

describe(HostObject, () => {
    it.each([
        { value: INHERITED_METHOD, valid: false, partition: 'custom inherited method' },
        { value: { toString: () => 'own' }, valid: true, partition: 'own callable method' },
        { value: { toString: 'not callable' }, valid: false, partition: 'own wrong-typed member' },
    ])('checks a prototype-key declaration against $partition', ({ value, valid }) => {
        assert.strictEqual(Schema.is(HostObject({ toString: HostObject.Callable }))(value), valid);
    });

    it.each([
        { value: null, valid: false, partition: 'null' },
        { value: INHERITED_MEMBER, valid: true, partition: 'inherited host member' },
    ])('validates host fields for $partition', ({ value, valid }) => {
        assert.strictEqual(Schema.is(HostObject({ active: Schema.Boolean, name: Schema.optionalKey(Schema.String) }))(value), valid);
    });

    it.each([
        { value: Object.assign(() => 'render', { status: 'ready' }), valid: true, partition: 'callable with fields' },
        { value: { status: 'ready' }, valid: false, partition: 'non-callable with fields' },
    ])('requires both a function and declared fields for $partition', ({ value, valid }) => {
        assert.strictEqual(Schema.is(HostObject.callable({ status: Schema.String }))(value), valid);
    });
});

describe('declaration catalog', () => {
    it('decodes whitespace alone as no text', () => {
        assert.deepStrictEqual(Schema.decodeSync(Declaration.TrimmedText)('\t\n '), Option.none());
    });

    it.effect(
        'catalog sorts an index without realizing definitions and realizes only the requested class or enumeration',
        Effect.fnUntraced(function* () {
            const atlas = Declaration.cases.Class.make({ name: 'Atlas', parents: [], constructible: true, fields: [], methods: [] });
            const chapter = Declaration.cases.Class.make({ name: 'Chapter', parents: [], constructible: false, fields: [], methods: [] });
            const order = Declaration.cases.Enumeration.make({ name: 'Order', members: [{ name: 'ASC', description: Option.none(), value: Option.some(1) }] });
            const loadAtlas = vi.fn<() => typeof atlas>(() => atlas);
            const loadChapter = vi.fn<() => typeof chapter>(() => chapter);
            const loadOrder = vi.fn<() => typeof order>(() => order);
            const { index, definition } = Declaration.catalog({ Chapter: loadChapter, Atlas: loadAtlas }, { Order: loadOrder });
            assert.deepStrictEqual({ classes: index.classes, enumerations: index.enumerations }, { classes: ['Atlas', 'Chapter'], enumerations: ['Order'] });
            assert.deepStrictEqual([loadAtlas.mock.calls.length, loadChapter.mock.calls.length, loadOrder.mock.calls.length], [0, 0, 0]);
            assert.strictEqual(yield* definition('atlas'), atlas);
            assert.deepStrictEqual([loadAtlas.mock.calls.length, loadChapter.mock.calls.length, loadOrder.mock.calls.length], [1, 0, 0]);
            assert.strictEqual(yield* definition('ORDER'), order);
            assert.deepStrictEqual([loadAtlas.mock.calls.length, loadChapter.mock.calls.length, loadOrder.mock.calls.length], [1, 0, 1]);
        }),
    );

    it.effect.each([
        { query: 'Printer', enumeration: 'Order', reason: 'Missing', candidates: ['Atlas', 'Order'] },
        { query: 'ATLAS', enumeration: 'Atlas', reason: 'Ambiguous', candidates: ['Atlas', 'Atlas'] },
    ])(
        'catalog refuses $query as $reason without evaluating candidate definitions',
        Effect.fnUntraced(function* ({ query, enumeration, reason, candidates }) {
            const atlas = vi.fn<() => typeof Declaration.cases.Class.Type>(() => Declaration.cases.Class.make({ name: 'Atlas', parents: [], constructible: false, fields: [], methods: [] }));
            const order = vi.fn<() => typeof Declaration.cases.Enumeration.Type>(() => Declaration.cases.Enumeration.make({ name: enumeration, members: [] }));
            const failure = yield* Effect.flip(Declaration.catalog({ Atlas: atlas }, { [enumeration]: order }).definition(query));
            assert.deepStrictEqual({ tag: failure._tag, reason: failure.reason._tag, subject: failure.subject, query: failure.query, candidates: failure.candidates }, { tag: 'SearchError', reason, subject: 'class or enumeration', query: Option.some(query), candidates });
            assert.deepStrictEqual([atlas.mock.calls.length, order.mock.calls.length], [0, 0]);
        }),
    );
});
