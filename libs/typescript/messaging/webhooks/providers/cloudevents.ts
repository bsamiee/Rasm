import { EventFormat } from '@rasm/cloudevents/format/event';
import { Struct } from 'effect';
import { Endpoint } from '#/endpoint';
import { Scheme } from '#/signing/scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const CloudEvents = Endpoint.make({
    protocol: Scheme.bearer,
    payload: EventFormat.JsonEvent,
    contentType: EventFormat.json.mediaType,
    deliveryId: Struct.get('id'),
    eventType: Struct.get('type'),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEvents };
