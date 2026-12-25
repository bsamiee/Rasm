import { Function, Schema, Tuple } from 'effect';
import { HttpServerResponse } from 'effect/http';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [TYPES] ---------------------------------------------------------------------------

const Payload = Schema.Union([
    Schema.Struct({ _tag: Schema.tagDefaultOmit('Ping'), type: Schema.Literal(0) }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('Event'), type: Schema.Literal(1), event: Schema.Struct({ type: Schema.NonEmptyString, timestamp: Schema.DateTimeUtcFromString, data: Schema.JsonObject.pipe(Schema.NullOr, Schema.optionalKey) }) }),
])
    .mapMembers(Tuple.map(Schema.fieldsAssign({ version: Schema.Literal(1), application_id: Schema.NonEmptyString })))
    .pipe(Schema.toTaggedUnion('_tag'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Discord = Endpoint.make({
    scheme: HeaderScheme.ed25519('x-signature-ed25519', { timestamp: { header: 'x-signature-timestamp' }, content: { separator: '' } }),
    payload: Payload,
    eventType: Payload.match({ Ping: Function.constUndefined, Event: ({ event }) => event.type }),
    handshake: Payload.match({ Ping: () => HttpServerResponse.empty(), Event: Function.constUndefined }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Discord };
