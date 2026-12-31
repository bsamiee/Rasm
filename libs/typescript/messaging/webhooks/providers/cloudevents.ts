import { ProtocolBinding } from '@rasm/cloudevents/bindings/protocol';
import type { CloudEventError } from '@rasm/cloudevents/errors';
import type { CloudEvent } from '@rasm/cloudevents/event';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { Option, Result, Schema, SchemaIssue } from 'effect';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [VALUES] --------------------------------------------------------------------------

const { http } = ProtocolBinding;

// --- [OPERATIONS] ----------------------------------------------------------------------

const single = (events: readonly CloudEvent[]) => (events.length === 1 ? events[0] : undefined);
const toSchemaError = ({ message }: CloudEventError) => new Schema.SchemaError(new SchemaIssue.InvalidValue({ message }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const CloudEvents = Endpoint.make({
    scheme: HeaderScheme.bearer,
    payload: Schema.Array(JsonFormat.definition),
    contentType: JsonFormat.batchMediaType,
    binding: {
        accepts: (headers) => http.accepts({ headers }),
        decode: (message) => Result.mapError(http.decode(message, JsonFormat), toSchemaError),
        encode: (events) => Result.mapBoth(http.encode(single(events) ?? events, JsonFormat), { onSuccess: ({ headers, body }) => ({ headers, body: Option.getOrElse(body, () => new Uint8Array()) }), onFailure: toSchemaError }),
    },
    deliveryId: (events) => single(events)?.id,
    eventType: (events) => single(events)?.type,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEvents };
