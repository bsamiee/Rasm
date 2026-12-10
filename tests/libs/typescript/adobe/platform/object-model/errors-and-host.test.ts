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
    it.each([
        { error: ObjectModelError.invalid('page index')(), reason: { _tag: 'Invalid' }, message: 'page index: invalid', severity: 'Info', ignore: true, attributes: { subject: 'page index', reason: 'Invalid' } },
        { error: ObjectModelError.refused('save')(), reason: { _tag: 'Refused' }, message: 'save: refused', severity: 'Info', ignore: true, attributes: { subject: 'save', reason: 'Refused' } },
        { error: ObjectModelError.unavailable('printer')(), reason: { _tag: 'Unavailable' }, message: 'printer: unavailable', severity: 'Warn', ignore: false, attributes: { subject: 'printer', reason: 'Unavailable' } },
        { error: ObjectModelError.of({ _tag: 'Cancelled' }, 'export')(), reason: { _tag: 'Cancelled' }, message: 'export: cancelled', severity: 'Info', ignore: true, attributes: { subject: 'export', reason: 'Cancelled' } },
        { error: ObjectModelError.thrown('script', Option.some(17))(), reason: { _tag: 'Thrown', line: Option.some(17) }, message: 'script: thrown (17)', severity: 'Info', ignore: true, attributes: { subject: 'script', reason: 'Thrown', line: 17 } },
        { error: ObjectModelError.thrown('script', Option.none())(), reason: { _tag: 'Thrown', line: Option.none() }, message: 'script: thrown', severity: 'Info', ignore: true, attributes: { subject: 'script', reason: 'Thrown' } },
    ] as const)('reports $message with its typed reason, severity, and attributes', ({ error, reason, message, severity, ignore, attributes }) => {
        assert.deepStrictEqual(error.reason, reason);
        assert.strictEqual(error.message, message);
        assert.deepStrictEqual(error[ErrorReporter.attributes], attributes);
        assert.strictEqual(error[ErrorReporter.severity], severity);
        assert.strictEqual(error[ErrorReporter.ignore], ignore);
    });

    it('preserves the signed integer from a numbered host exception in reporting and the cause', () => {
        const cause = Object.assign(new Error('cannot write'), { number: -54 });
        const error = ObjectModelError.thrown('write', Option.some(9))(cause);
        assert.strictEqual(error.cause, cause);
        assert.deepStrictEqual(error.number, Option.some(-54));
        assert.strictEqual(error.message, 'write: thrown (9) (error -54)');
        assert.deepStrictEqual(error[ErrorReporter.attributes], { subject: 'write', reason: 'Thrown', line: 9, number: -54 });
    });

    it.each([{}, { number: '54' }, { number: 2.5 }, { number: Infinity }, null])('does not promote malformed host number from %j', (cause) => {
        const error = ObjectModelError.refused('save')(cause);
        assert.deepStrictEqual(error.number, Option.none());
        assert.strictEqual(error.message, 'save: refused');
        assert.deepStrictEqual(error[ErrorReporter.attributes], { subject: 'save', reason: 'Refused' });
    });
});

describe(HostObject, () => {
    it.each([
        { value: {}, valid: false, partition: 'Object.prototype method alone' },
        { value: INHERITED_METHOD, valid: false, partition: 'custom inherited method' },
        { value: { toString: () => 'own' }, valid: true, partition: 'own callable method' },
        { value: { toString: 'not callable' }, valid: false, partition: 'own wrong-typed member' },
    ])('checks a prototype-key declaration against $partition', ({ value, valid }) => {
        assert.strictEqual(Schema.is(HostObject({ toString: HostObject.Callable }))(value), valid);
    });

    it.each([
        { value: { active: true }, valid: true, partition: 'absent optional member' },
        { value: { active: true, name: 'Cover' }, valid: true, partition: 'present optional member' },
        { value: { active: true, name: undefined }, valid: false, partition: 'explicit undefined' },
        { value: { active: true, name: 7 }, valid: false, partition: 'wrong-typed optional member' },
        { value: { name: 'Cover' }, valid: false, partition: 'absent required member' },
        { value: null, valid: false, partition: 'null' },
        { value: 'Cover', valid: false, partition: 'primitive' },
        { value: INHERITED_MEMBER, valid: true, partition: 'inherited host member' },
    ])('validates host fields for $partition', ({ value, valid }) => {
        assert.strictEqual(Schema.is(HostObject({ active: Schema.Boolean, name: Schema.optionalKey(Schema.String) }))(value), valid);
    });

    it.each([
        { value: Object.assign(() => 'render', { status: 'ready' }), valid: true, partition: 'callable with fields' },
        { value: () => 'render', valid: false, partition: 'callable without fields' },
        { value: { status: 'ready' }, valid: false, partition: 'non-callable with fields' },
        { value: Object.assign(() => 'render', { status: 3 }), valid: false, partition: 'callable with malformed fields' },
    ])('requires both a function and declared fields for $partition', ({ value, valid }) => {
        assert.strictEqual(Schema.is(HostObject.callable({ status: Schema.String }))(value), valid);
    });
});

describe('declaration catalog', () => {
    it.each([
        { text: '  Document \t\n', expected: Option.some('Document') },
        { text: '\t\n ', expected: Option.none() },
        { text: '', expected: Option.none() },
        { text: 'a  b', expected: Option.some('a  b') },
    ])('decodes whitespace in $text', ({ text, expected }) => {
        assert.deepStrictEqual(Schema.decodeSync(Declaration.TrimmedText)(text), expected);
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
