import { assert, it } from '@effect/vitest';
import { ProtocolBinding } from '@rasm/cloudevents/bindings/protocol';
import type { CloudEventError } from '@rasm/cloudevents/errors';
import { CloudEvent } from '@rasm/cloudevents/event';
import type { EventFormat } from '@rasm/cloudevents/format';
import { AvroFormat } from '@rasm/cloudevents/formats/avro';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { Arbitrary, Array, DateTime, Effect, Option, Record, Result, Schema, Struct } from 'effect';
import { type ProtobufDescriptor, ProtobufMessage } from 'effect/protobuf';

// --- [TYPES] ---------------------------------------------------------------------------

const JsonText = Schema.fromJsonString(Schema.Json);

// --- [OPERATIONS] ----------------------------------------------------------------------

const carriers = {
    ...Record.map({ json: JsonFormat, avro: AvroFormat, protobuf: ProtobufFormat }, (format: EventFormat) => (sent: CloudEvent) => Result.flatMap(format.encode(sent), ({ body }) => format.decode(body))),
    ...Record.map(Struct.pick(ProtocolBinding, ['http', 'nats', 'kafka', 'mqtt5', 'amqp']), (binding: ProtocolBinding) => (sent: CloudEvent) => Result.flatMap(binding.encode(sent), ({ headers, contentType, body }) => binding.decode({ headers, contentType: Option.getOrUndefined(contentType), body: Option.getOrNull(body) })).pipe(Result.map(Array.getUnsafe(0)))),
};

const encodeMessage = (message: object) =>
    Result.flatMap(
        Result.fromNullishOr(ProtobufFormat.definition.getMessage('io.cloudevents.v1.CloudEvent'), () => 'io.cloudevents.v1.CloudEvent'),
        (descriptor: ProtobufDescriptor.MessageDescriptor) => ProtobufMessage.encode(descriptor)(message),
    ).pipe(Result.getOrThrow);

const readHttp = Effect.fnUntraced(function* (event: CloudEvent) {
    const { headers, body } = Result.getOrThrow(ProtocolBinding.http.encode(event));
    const response = new Response(Option.getOrNull(body), { headers });
    const [mediaType = '', charset] = (response.headers.get('content-type') ?? '').split(/;\s*charset=/v);
    const content: unknown = yield* Effect.promise(() => (mediaType.endsWith('json') ? response.json() : response.bytes()));
    return {
        attributes: Record.fromEntries([...response.headers].filter(([name]) => name !== 'content-type').map(([name, value]) => [name, decodeURIComponent(value)])),
        mediaType,
        content: content instanceof Uint8Array && mediaType.startsWith('text') ? new TextDecoder(charset, { ignoreBOM: true }).decode(content) : content,
    };
});

// --- [FIXTURES] ------------------------------------------------------------------------

const required = { id: 'i', source: '/', type: 't' };
const typeUrl = 'type.googleapis.com/shop.Order';
const key = Arbitrary.schema(Schema.Literals(['__proto__', 'constructor', 'toString', 'value', 'sku']));
const record = <A>(value: Arbitrary.Arbitrary<A>) => Arbitrary.map(Arbitrary.array(Arbitrary.all([key, value]), { maxLength: 3 }), Object.fromEntries<A>);
const leaf = Arbitrary.map(Arbitrary.schema(Schema.Json), (value) => Schema.decodeSync(JsonText)(Schema.encodeSync(JsonText)(value)));
const shapes = { leaf, record: record(leaf), nested: record(record(leaf)), list: Arbitrary.array(record(record(leaf)), { maxLength: 2 }) };

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.prop(
    'forwards any event over any route so that another HTTP client reads what its producer wrote',
    {
        id: CloudEvent.NonEmptyString,
        note: CloudEvent.String,
        count: Schema.Int.check(Schema.isInt32()),
        time: Schema.Int.check(Schema.isBetween({ minimum: Date.parse('0001-01-01T00:00:00Z'), maximum: Date.parse('9999-12-31T23:59:59Z') })),
        value: Arbitrary.flatMap(Arbitrary.schema(Schema.Literals(Struct.keys(shapes))), (shape): Arbitrary.Arbitrary<Schema.Json> => shapes[shape]),
        text: CloudEvent.NonEmptyString,
        bytes: Schema.Uint8Array.check(Schema.isMinLength(1)),
        route: Arbitrary.array(Arbitrary.schema(Schema.Literals(Struct.keys(carriers))), { maxLength: 4 }),
    },
    Effect.fnUntraced(function* ({ id, note, count, time, value, text, bytes, route }) {
        const received = ProtobufFormat.decode(encodeMessage({ id, source: '/orders', spec_version: '1.0', type: 'com.example.order', attributes: { dataschema: { attr: { _tag: 'ce_string', value: typeUrl } } }, data: { _tag: 'proto_data', value: { type_url: typeUrl, value: bytes } } }));
        const produced = CloudEvent.make({ id, source: '/orders', type: 'com.example.order' });
        const attributes = { 'ce-id': id, 'ce-source': '/orders', 'ce-type': 'com.example.order', 'ce-specversion': '1.0', 'ce-time': DateTime.formatIso(DateTime.makeUnsafe(time)), 'ce-note': note, 'ce-count': `${count}`, 'ce-constructor': bytes.toBase64() };
        const contents = [
            { event: produced.with({}), expected: { attributes, mediaType: '', content: new Uint8Array() } },
            { event: produced.with({ data: Option.some(value) }), expected: { attributes, mediaType: 'application/json', content: value } },
            { event: produced.with({ datacontenttype: 'application/vnd.order+json', data: Option.some(value) }), expected: { attributes, mediaType: 'application/vnd.order+json', content: value } },
            { event: produced.with({ datacontenttype: 'text/plain; charset=iso-8859-1', data: Option.some(text) }), expected: { attributes, mediaType: 'text/plain', content: text } },
            { event: produced.with({ datacontenttype: 'image/png; name="50%25 off"', data: Option.some(bytes) }), expected: { attributes, mediaType: 'image/png; name="50%25 off"', content: bytes } },
            { event: received, expected: { attributes: { ...attributes, 'ce-dataschema': `https://${typeUrl}` }, mediaType: 'application/protobuf', content: bytes } },
        ];
        const arrived = contents.map(({ event }) => route.reduce<Result.Result<CloudEvent, CloudEventError>>((held, name) => Result.flatMap(held, carriers[name]), Result.flatMap(event, (sent) => sent.with({ time: DateTime.makeUnsafe(time), extensions: { note, count, constructor: bytes } }))));
        const read = yield* Effect.forEach(arrived, (event) => readHttp(Result.getOrThrow(event)));
        assert.deepStrictEqual(
            read,
            contents.map(({ expected }) => expected),
        );
    }),
);

it.each([
    { carrier: 'JSON', decode: () => JsonFormat.decode('{"specversion":"1.0","id":"i","source":"/","type":"t","__proto__":"x"}') },
    { carrier: 'Avro', decode: () => AvroFormat.decode(AvroFormat.definition.toBuffer({ attribute: { ...required, specversion: '1.0', ['__proto__']: 'x' }, data: null })) },
    { carrier: 'Protobuf', decode: () => ProtobufFormat.decode(encodeMessage({ ...required, spec_version: '1.0', attributes: { ['__proto__']: { attr: { _tag: 'ce_string', value: 'x' } } } })) },
    ...Struct.keys(Struct.pick(ProtocolBinding, ['http', 'nats', 'kafka', 'mqtt5', 'amqp'])).map((carrier) => ({
        carrier,
        decode: () => {
            const { headers } = Result.getOrThrow(ProtocolBinding[carrier].encode(CloudEvent.make(required)));
            return ProtocolBinding[carrier].decode({ headers: { ...headers, [`${ProtocolBinding[carrier].prefixes[0]}__proto__`]: 'x' } });
        },
    })),
])('refuses an attribute named __proto__ over $carrier in place of dropping it', ({ decode }) => {
    const failure = decode().pipe(Result.getFailure<unknown, CloudEventError>, Option.getOrThrow);
    assert.strictEqual(failure.reason._tag, 'Malformed');
});

it.each([JsonFormat, ProtobufFormat])('carries a $batchMediaType batch in order, the empty one included', (format) => {
    const events = ['i', 'j', 'k'].map((id) => CloudEvent.make({ id, source: '/', type: 't', data: Option.some(id) }));
    const carried = [events, []].map((batch) => Result.flatMap<{ readonly body: string | Uint8Array }, CloudEventError, readonly CloudEvent[], CloudEventError>(format.encode(batch), ({ body }) => format.decodeBatch(body)));
    assert.deepStrictEqual(carried, [Result.succeed(events), Result.succeed([])]);
});
