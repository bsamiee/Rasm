import { Schema, Struct } from 'effect';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Cloudflare = Endpoint.make({
    scheme: HeaderScheme.token('cf-webhook-auth'),
    payload: Schema.Struct({ text: Schema.String, ts: Schema.optionalKey(HeaderScheme.EpochSeconds), data: Schema.optionalKey(Schema.JsonObject), ...Struct.Record(['name', 'account_id', 'policy_id', 'policy_name', 'alert_type', 'alert_correlation_id', 'alert_event'], Schema.optionalKey(Schema.String)) }),
    eventType: Struct.get('alert_type'),
    timestamp: Struct.get('ts'),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Cloudflare };
