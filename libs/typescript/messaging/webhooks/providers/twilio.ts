import { Schema } from 'effect';
import { Endpoint } from '#/endpoint';
import { TwilioScheme } from '#/signing/twilio';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Twilio = Endpoint.make({ scheme: new TwilioScheme({}), payload: Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.NonEmptyArray(Schema.String)])), contentType: 'application/x-www-form-urlencoded', deliveryId: (_, headers) => headers['i-twilio-idempotency-token'] });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Twilio };
