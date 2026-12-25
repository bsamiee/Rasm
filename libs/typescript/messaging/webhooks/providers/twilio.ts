import { Schema } from 'effect';
import { Endpoint } from '#/endpoint';
import { TwilioScheme } from '#/signing/twilio-scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Twilio = Endpoint.make({ scheme: TwilioScheme, payload: Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.NonEmptyArray(Schema.String)])), contentType: 'application/x-www-form-urlencoded' });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Twilio };
