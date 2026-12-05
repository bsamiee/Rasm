import { Array, Schema, Struct } from 'effect';
import { Endpoint } from '#/endpoint';
import { Scheme } from '#/signing/scheme';

// --- [MODELS] --------------------------------------------------------------------------

const NodeData = Schema.Struct(Struct.Record(['nodeID', 'deviceName', 'managedBy', 'actor', 'url'], Schema.String));
const OptionalData = Schema.OptionFromOptionalNullOr(Schema.JsonObject);

const tagEvent = <const Tag extends string, Type extends Schema.Top, Data extends Schema.Top>(tag: Tag, type: Type, data: Data) =>
    Schema.Struct({
        _tag: Schema.tagDefaultOmit(tag),
        timestamp: Schema.DateTimeUtcFromString,
        version: Schema.Int,
        tailnet: Schema.String,
        message: Schema.String,
        type,
        data,
    });

const Event = Schema.Union([
    tagEvent('Node', Schema.Literals(['nodeCreated', 'nodeNeedsApproval', 'nodeApproved', 'nodeNeedsAuthorization', 'nodeAuthorized', 'nodeDeleted']), NodeData),
    tagEvent('KeyExpiry', Schema.Literals(['nodeKeyExpiringInOneDay', 'nodeKeyExpired']), NodeData.pipe(Schema.fieldsAssign({ expiration: Schema.DateTimeUtcFromString }))),
    tagEvent('Policy', Schema.Literal('policyUpdate'), Schema.Struct(Struct.Record(['newPolicy', 'oldPolicy', 'url', 'actor'], Schema.String))),
    tagEvent(
        'Role',
        Schema.Literal('userRoleUpdated'),
        Schema.Struct({
            ...Struct.Record(['user', 'url', 'actor'], Schema.String),
            ...Struct.Record(['oldRoles', 'newRoles'], Schema.Array(Schema.String)),
        }),
    ),
    tagEvent('Misconfiguration', Schema.Literals(['subnetIPForwardingNotEnabled', 'exitNodeIPForwardingNotEnabled']), OptionalData),
    tagEvent('TailnetLock', Schema.Literals(['nodeNeedsSignature', 'nodeSigned']), OptionalData),
    tagEvent('User', Schema.Literals(['userCreated', 'userNeedsApproval', 'userApproved', 'userSuspended', 'userRestored', 'userDeleted']), OptionalData),
    tagEvent('Webhook', Schema.Literals(['test', 'webhookDeleted', 'webhookUpdated']), OptionalData),
    tagEvent('Other', Schema.String, OptionalData),
]).pipe(Schema.toTaggedUnion('_tag'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Tailscale = Endpoint.make({
    protocol: Scheme.tailscale,
    payload: Schema.Array(Event),
    eventType: (events) => (Array.isReadonlyArrayNonEmpty(events) && events.every(({ type }) => type === events[0].type) ? events[0].type : undefined),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tailscale };
