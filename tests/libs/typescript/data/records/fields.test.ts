import { assert, it } from '@effect/vitest';
import { RecordFields } from '@rasm/records/fields';
import { Array, ByteSize, DateTime, Duration, HashSet, Option, Record, Redacted, Result, Schema, SchemaIssue, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const unlimited = { minimum: undefined, maximum: undefined, step: undefined };

// --- [TYPES] ---------------------------------------------------------------------------

interface Folder {
    readonly name: string;
    readonly children: readonly Folder[];
}

const Folder = Schema.Struct({ name: Schema.NonEmptyString, children: Schema.Array(Schema.suspend((): Schema.Codec<Folder> => Folder)) });

const Listing = Schema.Struct({
    port: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 65_535 })).annotate({ title: 'Port', description: 'Where it listens' }),
    maxRetries: Schema.optionalKey(Schema.FiniteFromString),
    HTTPProxy: Schema.OptionFromNullOr(Schema.NonEmptyString),
    seats: Schema.OptionFromNullOr(Schema.Int),
    size: Schema.OptionFromOptionalKey(Schema.ByteSize),
    note: Schema.NullOr(Schema.NonEmptyString),
    name: Schema.NonEmptyString.pipe(Schema.annotateKey({ messageMissingKey: 'Enter a name' })),
    remark: Schema.String,
    mode: Schema.Literals(['fast', 'safe']),
    tags: Schema.Array(Schema.String),
    days: Schema.Array(Schema.Literals(['mon', 'tue'])).check(Schema.isMinLength(1)),
    token: Schema.RedactedFromValue(Schema.NonEmptyString),
    at: Schema.DateTimeUtcFromMillis,
    active: Schema.BooleanFromBit,
    owner: Schema.Struct({ email: Schema.optionalKey(Schema.NonEmptyString), age: Schema.Int }),
    plan: Schema.TaggedUnion({ Free: {}, Paid: { seats: Schema.Int } }),
    folder: Folder,
    labels: Schema.Record(Schema.String, Schema.String),
    nick: Schema.String.check(Schema.isNonEmpty({ message: 'Enter a nickname' }), Schema.isMaxLength(9, { message: 'Nine letters at most' })),
    crew: Schema.Array(Schema.String).check(Schema.isMinLength(1, { message: 'Name a person' })),
    span: Schema.OptionFromNullOr(Schema.DurationFromString),
    sides: Schema.NonEmptyArray(Schema.Literals(['left', 'right'])),
    answer: Schema.Literals(['Y', 'N']).transform(['yes', 'no']),
    format: Schema.optionalKey(Schema.Literal('pdf')),
    seen: Schema.HashSet(Schema.String),
    seal: Schema.UndefinedOr(Schema.NonEmptyString),
    handle: Schema.instanceOf(AbortController),
});

const Form = Schema.Struct(Struct.pick(Listing.fields, ['port', 'owner', 'name', 'maxRetries'])).check(Schema.makeFilter(({ port, owner }) => (port > owner.age ? undefined : { path: ['port'], issue: 'Expected a port above the age' })));
const Written = Schema.Struct(Struct.omit(Listing.fields, ['handle']));

// --- [FIXTURES] ------------------------------------------------------------------------

const fields = RecordFields(Listing);
const forms = RecordFields({ fields: { row: Written, form: Form } });

const issues = SchemaIssue.makeFormatterStandardSchemaV1();
const decode = <S extends Schema.ConstraintDecoder<unknown>>(schema: S, text: unknown) => Result.mapError(Schema.decodeUnknownResult(schema, { errors: 'all' })(text), ({ issue }) => issues(issue).issues.map(({ message, path = [] }) => ({ message, path })));
const read = (name: keyof typeof fields, text: unknown) => decode<Schema.Codec<unknown>>(Schema.make(fields[name].text.ast), text);

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CODECS]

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
    { name: 'span', text: '5000 millis', value: Option.some(Duration.seconds(5)) },
    { name: 'sides', text: ['left'], value: ['left'] },
    { name: 'answer', text: 'no', value: 'no' },
    { name: 'format', text: 'pdf', value: 'pdf' },
    { name: 'seen', text: ['a'], value: HashSet.make('a') },
    { name: 'folder', text: { name: 'a', children: [{ name: 'b', children: [] }] }, value: { name: 'a', children: [{ name: 'b', children: [] }] } },
] as const)('reads $text of $name as its value and writes the value back as that text', ({ name, text, value }) => {
    assert.deepStrictEqual(read(name, text), Result.succeed(value));
    assert.deepStrictEqual(Schema.encodeUnknownSync(Schema.make<Schema.Codec<unknown>>(fields[name].text.ast))(value), text);
});

it.prop('reads back any row it wrote as text', { row: Written }, ({ row }) => Schema.toEquivalence(Written)(Schema.decodeSync(forms.row.text)(Schema.encodeSync(forms.row.text)(row)), row));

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
            nick: [true, missing('Enter a nickname')],
            crew: [true, missing('Name a person')],
            span: [false, Result.succeed(Option.none())],
            format: [false, Result.succeed(undefined)],
            seen: [false, Result.succeed(HashSet.empty())],
            seal: [false, Result.succeed(undefined)],
        },
    );
});

it.each([
    { name: 'size', text: '5 MiB', value: Option.some(ByteSize.mebibytes(5)) },
    { name: 'at', text: '2026-01-02', value: DateTime.makeUnsafe('2026-01-02T00:00:00.000Z') },
    { name: 'span', text: '5 seconds', value: Option.some(Duration.seconds(5)) },
] as const)('reads $text as a person types it for $name', ({ name, text, value }) => {
    assert.deepStrictEqual(read(name, text), Result.succeed(value));
});

it('hands on the value of a field no text stands for', () => {
    const handle = new AbortController();
    assert.deepStrictEqual(read('handle', handle), Result.succeed(handle));
});

it('reads a secret from text as a redacted value', () => {
    assert.strictEqual(Redacted.value(Schema.decodeSync(fields.token.text)('s3cret')), 's3cret');
});

// --- [VALIDATION]

it('blames the case of a union an answer names, and no other', () => {
    assert.deepStrictEqual(read('plan', { _tag: 'Paid', seats: 'x' }), Result.fail([{ message: 'Expected a string representing a finite number', path: ['seats'] }]));
});

it('names every wrong answer of a form by its path, a rule over two of them included', () => {
    const submit = (typed: unknown) => Result.mapError(decode(forms.form.text, typed), Array.map(Struct.get('path')));
    assert.deepStrictEqual(submit({ port: '70000', owner: { age: 'x' } }), Result.fail([['port'], ['name'], ['owner', 'age']]));
    assert.deepStrictEqual(submit({ port: '3', owner: { age: '30' }, name: 'a' }), Result.fail([['port']]));
    assert.deepStrictEqual(submit({ port: '80', owner: { age: '30' }, name: 'a', maxRetries: '' }), Result.succeed({ port: 80, owner: { age: 30 }, name: 'a' }));
});

// --- [LABELS]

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

// --- [CONTROLS]

it('gives each field the control its values take', () => {
    assert.deepStrictEqual(
        Record.map(fields, ({ control }) => control._tag),
        {
            port: 'Number',
            maxRetries: 'Number',
            HTTPProxy: 'Text',
            seats: 'Number',
            size: 'Text',
            note: 'Text',
            name: 'Text',
            remark: 'Text',
            mode: 'Choice',
            tags: 'List',
            days: 'Choices',
            token: 'Text',
            at: 'Instant',
            active: 'Flag',
            owner: 'Record',
            plan: 'Union',
            folder: 'Record',
            labels: 'Opaque',
            nick: 'Text',
            crew: 'List',
            span: 'Text',
            sides: 'Choices',
            answer: 'Choice',
            format: 'Choice',
            seen: 'List',
            seal: 'Text',
            handle: 'Opaque',
        },
    );
    assert.deepStrictEqual(
        [fields.token.control, fields.remark.control],
        [
            { _tag: 'Text', secret: true, limits: { ...unlimited, minimum: { value: 1, exclusive: false } } },
            { _tag: 'Text', secret: false, limits: unlimited },
        ],
    );
});

it.each([
    { name: 'mode', options: ['fast', 'safe'], answers: ['fast', 'safe'] },
    { name: 'days', options: ['mon', 'tue'], answers: [['mon'], ['tue']] },
    { name: 'sides', options: ['left', 'right'], answers: [['left'], ['right']] },
    { name: 'answer', options: ['yes', 'no'], answers: ['yes', 'no'] },
    { name: 'format', options: ['pdf'], answers: ['pdf'] },
] as const)('offers $options for $name, and reads each as the value it stands for', ({ name, options, answers }) => {
    assert.deepInclude(fields[name].control, { options: options.map((value) => ({ value, title: value })) });
    assert.deepStrictEqual(
        fields[name].options,
        options.map((value) => ({ value, label: value })),
    );
    assert.deepStrictEqual(
        answers.map((answer) => read(name, answer)),
        answers.map((answer) => Result.succeed(answer)),
    );
});

it('holds the narrowest of the bounds a value passes, and the step it moves by', () => {
    const epoch = DateTime.toDateUtc(DateTime.makeUnsafe(0));
    const later = DateTime.toDateUtc(DateTime.makeUnsafe(5));
    const bounded = RecordFields({
        fields: {
            stacked: Schema.Finite.check(Schema.isGreaterThan(0), Schema.isGreaterThanOrEqualTo(0), Schema.isLessThan(20), Schema.isBetween({ minimum: -5, maximum: 30 }), Schema.isMultipleOf(5)),
            whole: Schema.Int,
            paired: Schema.Int.check(Schema.isMultipleOf(4)),
            dated: Schema.Date.check(Schema.isGreaterThanDate(epoch), Schema.isGreaterThanOrEqualToDate(later)),
            worded: Schema.String.check(Schema.isMaxLength(12), Schema.isMaxLength(9)),
            filled: Schema.NonEmptyArray(Schema.Literals(['a'])).check(Schema.isMaxLength(4)),
        },
    });
    assert.deepStrictEqual(Record.map(bounded, Struct.get('control')), {
        stacked: { _tag: 'Number', limits: { minimum: { value: 0, exclusive: true }, maximum: { value: 20, exclusive: true }, step: 5 } },
        whole: { _tag: 'Number', limits: { ...unlimited, step: 1 } },
        paired: { _tag: 'Number', limits: { ...unlimited, step: 4 } },
        dated: { _tag: 'Instant', limits: { ...unlimited, minimum: { value: later, exclusive: false } } },
        worded: { _tag: 'Text', secret: false, limits: { ...unlimited, maximum: { value: 9, exclusive: false } } },
        filled: { _tag: 'Choices', options: [{ value: 'a', title: 'a' }], limits: { ...unlimited, minimum: { value: 1, exclusive: false }, maximum: { value: 4, exclusive: false } } },
    });
});
