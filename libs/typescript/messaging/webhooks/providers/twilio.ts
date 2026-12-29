import { Schema } from 'effect';
import { HttpBody, UrlParams } from 'effect/http';
import { Endpoint } from '#/endpoint';
import { TwilioScheme } from '#/signing/twilio-scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Twilio = Endpoint.make({ scheme: TwilioScheme, payload: Schema.RecordFromUrlParams.to, contentType: HttpBody.urlParams(UrlParams.empty).contentType });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Twilio };
