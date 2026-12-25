import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { Struct } from 'effect';
import { Endpoint } from '#/endpoint';
import { Scheme } from '#/signing/scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const CloudEvents: Endpoint<typeof Scheme.bearer, typeof JsonFormat.definition> = Endpoint.make({ protocol: Scheme.bearer, payload: JsonFormat.definition, contentType: JsonFormat.mediaType, deliveryId: Struct.get('id'), eventType: Struct.get('type') });

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEvents };
