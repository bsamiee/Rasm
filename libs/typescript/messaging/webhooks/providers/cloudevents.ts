import { ProtocolBinding } from '@rasm/cloudevents/bindings/protocol';
import type { CloudEventError } from '@rasm/cloudevents/errors';
import type { CloudEvent } from '@rasm/cloudevents/event';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { Option, Result, Schema, SchemaIssue } from 'effect';
import type { Headers } from 'effect/http';
import { MIMEType } from 'whatwg-mimetype';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { http } = ProtocolBinding;
const mediaTypes = new Set(http.formats.flatMap(({ mediaType, batchMediaType }) => [mediaType, batchMediaType]));
const accepts = (headers: Headers.Headers) => http.contentMode({ headers }) === 'Binary' || mediaTypes.has(MIMEType.parse(headers['content-type'] ?? '')?.essence ?? '');
const refuse = ({ message }: CloudEventError) => new Schema.SchemaError(new SchemaIssue.InvalidValue({ message }));
const single = (events: readonly CloudEvent[]) => (events.length === 1 ? events[0] : undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

const CloudEvents = Endpoint.make({
    scheme: HeaderScheme.bearer,
    payload: Schema.Array(JsonFormat.definition),
    contentType: JsonFormat.batchMediaType,
    binding: {
        accepts,
        decode: (message) => Result.mapError(http.decode(accepts(message.headers) ? message : { ...message, contentType: JsonFormat.mediaType }), refuse),
        encode: (events) => Result.mapBoth(http.encode(single(events) ?? events, JsonFormat), { onSuccess: ({ headers, body }) => ({ headers, body: Option.getOrElse(body, () => new Uint8Array()) }), onFailure: refuse }),
    },
    deliveryId: (events) => single(events)?.id,
    eventType: (events) => single(events)?.type,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEvents };
