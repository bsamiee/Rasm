import { Schema } from 'effect';
import { HttpBody, UrlParams } from 'effect/http';
import { Endpoint } from '#/endpoint';
import { TwilioScheme } from '#/signing/twilio-scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Twilio = Endpoint.make({ scheme: TwilioScheme, payload: Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.NonEmptyArray(Schema.String)])), contentType: HttpBody.urlParams(UrlParams.empty).contentType });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Twilio };
