import { assert, it } from '@effect/vitest';
import { RecordFields } from '@rasm/records/fields';
import { Array, ByteSize, DateTime, Option, Record, Redacted, Result, Schema, SchemaIssue, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Folder {
    readonly name: string;
    readonly children: readonly Folder[];
}
const Folder = Schema.Struct({ name: Schema.NonEmptyString, children: Schema.Array(Schema.suspend((): Schema.Codec<Folder> => Folder)) });
const Listing = Schema.Struct({
    port: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 65_535 })).annotate({ title: 'Port', description: 'Where it listens' }),
    maxRetries: Schema.optionalKey(Schema.FiniteFromString),
    HTTPProxy: Schema.OptionFromNullOr(Schema.String),
    seats: Schema.OptionFromNullOr(Schema.Int),
    size: Schema.OptionFromOptionalKey(Schema.ByteSize),
    note: Schema.NullOr(Schema.String),
    name: Schema.NonEmptyString.pipe(Schema.annotateKey({ messageMissingKey: 'Enter a name' })),
    remark: Schema.String,
    mode: Schema.Literals(['fast', 'safe']),
    tags: Schema.Array(Schema.String),
    days: Schema.Array(Schema.Literals(['mon', 'tue'])).check(Schema.isMinLength(1)),
    token: Schema.RedactedFromValue(Schema.String),
    at: Schema.DateTimeUtcFromMillis,
    active: Schema.BooleanFromBit,
    owner: Schema.Struct({ email: Schema.optionalKey(Schema.String), age: Schema.Int }),
    plan: Schema.TaggedUnion({ Free: {}, Paid: { seats: Schema.Int } }),
    folder: Folder,
    labels: Schema.Record(Schema.String, Schema.String),
});
const Form = Schema.Struct(Struct.pick(Listing.fields, ['port', 'owner', 'name', 'maxRetries'])).check(Schema.makeFilter(({ port, owner }) => (port > owner.age ? undefined : { path: ['port'], issue: 'Expected a port above the age' })));

// --- [FIXTURES] ------------------------------------------------------------------------

const fields = RecordFields(Listing);
const issues = SchemaIssue.makeFormatterStandardSchemaV1();
const decode = <S extends Schema.ConstraintDecoder<unknown>>(schema: S, text: unknown) => Result.mapError(Schema.decodeUnknownResult(schema, { errors: 'all' })(text), ({ issue }) => issues(issue).issues.map(({ message, path = [] }) => ({ message, path })));
const read = (name: keyof typeof fields, text: unknown) => decode<Schema.Codec<unknown>>(Schema.make(fields[name].text.ast), text);

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { name: 'port', text: '80', value: 80 },
    { name: 'maxRetries', text: '2.5', value: 2.5 },
    { name: 'HTTPProxy', text: 'null', value: Option.some('null') },
    { name: 'seats', text: '4', value: Option.some(4) },
    { name: 'size', text: '5242880 bytes', value: Option.some(ByteSize.mebibytes(5)) },
    { name: 'note', text: 'null', value: 'null' },
    { name: 'mode', text: 'safe', value: 'safe' },
    { name: 'days', text: ['tue', 'mon'], value: ['tue', 'mon'] },
    { name: 'active', text: 'true', value: true },
    { name: 'owner', text: { email: '', age: '3' }, value: { age: 3 } },
    { name: 'plan', text: { _tag: 'Paid', seats: '3' }, value: { _tag: 'Paid', seats: 3 } },
    { name: 'folder', text: { name: 'a', children: [{ name: 'b', children: [] }] }, value: { name: 'a', children: [{ name: 'b', children: [] }] } },
] as const)('reads $text of $name as its value and writes the value back as that text', ({ name, text, value }) => {
    assert.deepStrictEqual(read(name, text), Result.succeed(value));
    assert.deepStrictEqual(Schema.encodeUnknownSync(Schema.make<Schema.Codec<unknown>>(fields[name].text.ast))(value), text);
});

it('reads blank text as the absence each field allows, and as a missing answer where it allows none', () => {
    const missing = (message: string) => Result.fail([{ message, path: [] }]);
    assert.deepStrictEqual(
        Record.map(fields, ({ required }, name) => [required, read(name, '')] as const),
        {
            ...Record.map(fields, () => [true, missing('Expected a value')] as const),
            maxRetries: [false, Result.succeed(undefined)],
            HTTPProxy: [false, Result.succeed(Option.none())],
            seats: [false, Result.succeed(Option.none())],
            size: [false, Result.succeed(Option.none())],
            note: [false, Result.succeed(null)],
            name: [true, missing('Enter a name')],
            remark: [false, Result.succeed('')],
            tags: [false, Result.succeed([])],
        },
    );
});

it('reads the short forms a person types', () => {
    assert.deepStrictEqual([read('size', '5 MiB'), read('at', '2026-01-02')], [Result.succeed(Option.some(ByteSize.mebibytes(5))), Result.succeed(DateTime.makeUnsafe('2026-01-02T00:00:00.000Z'))]);
});

it('blames the case of a union an answer names, and no other', () => {
    assert.deepStrictEqual(read('plan', { _tag: 'Paid', seats: 'x' }), Result.fail([{ message: 'Expected a string representing a finite number', path: ['seats'] }]));
});

it('names every wrong answer of a form by its path, a rule over two of them included', () => {
    const submit = (typed: unknown) => Result.mapError(decode(RecordFields.text(Form), typed), Array.map(Struct.get('path')));
    assert.deepStrictEqual(submit({ port: '70000', owner: { age: 'x' } }), Result.fail([['port'], ['name'], ['owner', 'age']]));
    assert.deepStrictEqual(submit({ port: '3', owner: { age: '30' }, name: 'a' }), Result.fail([['port']]));
    assert.deepStrictEqual(submit({ port: '80', owner: { age: '30' }, name: 'a', maxRetries: '' }), Result.succeed({ port: 80, owner: { age: 30 }, name: 'a' }));
});

it('titles a field by its schema, else by the words of its name, and keeps initials', () => {
    assert.deepStrictEqual(
        [fields.port, fields.maxRetries, fields.HTTPProxy].map(({ title, description }) => [title, description]),
        [
            ['Port', 'Where it listens'],
            ['Max retries', undefined],
            ['HTTP proxy', undefined],
        ],
    );
});

it('takes the texts of a language from its caller, and keeps those of the schema for the rest', () => {
    const { mode, port } = RecordFields(Listing, { mode: { title: 'Modus', options: { fast: 'Schnell' } } });
    assert.deepStrictEqual(
        [mode.title, mode.control, port.title],
        [
            'Modus',
            {
                _tag: 'Choice',
                options: [
                    { value: 'fast', title: 'Schnell' },
                    { value: 'safe', title: 'safe' },
                ],
            },
            'Port',
        ],
    );
});

it('gives each field the control its values take', () => {
    assert.deepStrictEqual(
        Record.map(fields, ({ control }) => control._tag),
        { port: 'Number', maxRetries: 'Number', HTTPProxy: 'Text', seats: 'Number', size: 'Text', note: 'Text', name: 'Text', remark: 'Text', mode: 'Choice', tags: 'List', days: 'Choices', token: 'Text', at: 'Instant', active: 'Flag', owner: 'Record', plan: 'Union', folder: 'Record', labels: 'Opaque' },
    );
    assert.deepStrictEqual(
        [fields.token.control, fields.note.control],
        [
            { _tag: 'Text', secret: true, limits: {} },
            { _tag: 'Text', secret: false, limits: {} },
        ],
    );
});

it('holds the narrowest of the bounds a value passes, and the step it moves by', () => {
    const epoch = DateTime.toDateUtc(DateTime.makeUnsafe(0));
    const later = DateTime.toDateUtc(DateTime.makeUnsafe(5));
    const bounded = RecordFields({
        fields: {
            stacked: Schema.Finite.check(Schema.isGreaterThan(0), Schema.isGreaterThanOrEqualTo(0), Schema.isLessThan(20), Schema.isBetween({ minimum: -5, maximum: 30 }), Schema.isMultipleOf(5)),
            whole: Schema.Int,
            dated: Schema.Date.check(Schema.isGreaterThanDate(epoch), Schema.isGreaterThanOrEqualToDate(later)),
            worded: Schema.String.check(Schema.isMaxLength(12), Schema.isMaxLength(9)),
        },
    });
    assert.deepStrictEqual(Record.map(bounded, Struct.get('control')), {
        stacked: { _tag: 'Number', limits: { minimum: { value: 0, exclusive: true }, maximum: { value: 20, exclusive: true }, step: 5 } },
        whole: { _tag: 'Number', limits: { step: 1 } },
        dated: { _tag: 'Instant', limits: { minimum: { value: later, exclusive: false } } },
        worded: { _tag: 'Text', secret: false, limits: { maximum: { value: 9, exclusive: false } } },
    });
});

it('reads a secret from text as a redacted value', () => {
    assert.strictEqual(Redacted.value(Schema.decodeSync(fields.token.text)('s3cret')), 's3cret');
});
