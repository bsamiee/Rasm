import { Duration, Schema, Struct, Tuple } from 'effect';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [TYPES] ---------------------------------------------------------------------------

const optionalJson = Schema.JsonObject.pipe(Schema.NullOr, Schema.optionalKey);
const optionalString = Schema.String.pipe(Schema.NullOr, Schema.optionalKey);
const appFields = Struct.Record(['appUserId', 'oauthClientId'], Schema.String);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Linear = Endpoint.make({
    scheme: HeaderScheme.hmac('linear-signature', { id: { header: 'linear-delivery' } }),
    payload: Schema.Union([
        Schema.Struct({ type: Schema.Literal('IssueSLA'), issueData: Schema.JsonObject, url: optionalString }),
        Schema.Struct({ type: Schema.Literal('OAuthApp'), oauthClientId: Schema.String }),
        Schema.Struct({ type: Schema.Literal('AppUserNotification'), ...appFields, notification: Schema.JsonObject }),
        Schema.Struct({ type: Schema.Literal('PermissionChange'), ...appFields, ...Struct.Record(['addedTeamIds', 'removedTeamIds'], Schema.Array(Schema.String)), canAccessAllPublicTeams: Schema.Boolean }),
        Schema.Struct({ type: Schema.Literal('AgentSessionEvent'), ...appFields, agentSession: Schema.JsonObject, agentActivity: optionalJson, ...Struct.Record(['guidance', 'previousComments'], Schema.Array(Schema.JsonObject).pipe(Schema.NullOr, Schema.optionalKey)), promptContext: optionalString }),
        Schema.Struct({ type: Schema.NonEmptyString, data: Schema.JsonObject, ...Struct.Record(['actor', 'updatedFrom'], optionalJson), url: optionalString }),
    ]).mapMembers(Tuple.map(Schema.fieldsAssign({ action: Schema.NonEmptyString, ...Struct.Record(['organizationId', 'webhookId'], Schema.String), createdAt: Schema.DateTimeUtcFromString, webhookTimestamp: Schema.DateTimeUtcFromMillis }))),
    tolerance: Duration.minutes(1),
    timestamp: Struct.get('webhookTimestamp'),
    eventType: ({ type, action }) => `${type}.${action}`,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Linear };
