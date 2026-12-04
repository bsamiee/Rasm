import { Schema, Struct, Tuple } from 'effect';
import { Endpoint } from '#/endpoint';
import { Scheme } from '#/signing/scheme';

// --- [MODELS] --------------------------------------------------------------------------

const NodeData = Schema.Struct(Struct.Record(['nodeID', 'deviceName', 'managedBy', 'actor', 'url'], Schema.String));

const Event = Schema.Union([
    Schema.Struct({
        _tag: Schema.tagDefaultOmit('Node'),
        type: Schema.Literals(['nodeCreated', 'nodeNeedsApproval', 'nodeApproved', 'nodeDeleted']),
        data: NodeData,
    }),
    Schema.Struct({
        _tag: Schema.tagDefaultOmit('KeyExpiry'),
        type: Schema.Literals(['nodeKeyExpiringInOneDay', 'nodeKeyExpired']),
        data: NodeData.mapFields(Struct.assign({ expiration: Schema.DateTimeUtcFromString })),
    }),
    Schema.Struct({
        _tag: Schema.tagDefaultOmit('Policy'),
        type: Schema.Literals(['policyUpdate']),
        data: Schema.Struct(Struct.Record(['newPolicy', 'oldPolicy', 'url', 'actor'], Schema.String)),
    }),
    Schema.Struct({
        _tag: Schema.tagDefaultOmit('Role'),
        type: Schema.Literals(['userRoleUpdated']),
        data: Schema.Struct({
            ...Struct.Record(['user', 'url', 'actor'], Schema.String),
            ...Struct.Record(['oldRoles', 'newRoles'], Schema.Array(Schema.String)),
        }),
    }),
    Schema.Struct({
        _tag: Schema.tagDefaultOmit('Other'),
        type: Schema.String,
        data: Schema.OptionFromOptionalNullOr(Schema.Record(Schema.String, Schema.Json)),
    }),
])
    .mapMembers(
        Tuple.map(
            Schema.fieldsAssign({
                timestamp: Schema.DateTimeUtcFromString,
                version: Schema.Int,
                tailnet: Schema.String,
                message: Schema.String,
            }),
        ),
    )
    .pipe(Schema.toTaggedUnion('_tag'));

const Batch = Schema.Array(Event);

const Tailscale = {
    Event,
    Batch,
    EventType: Schema.Literals([...Event.cases.Node.fields.type.literals, ...Event.cases.KeyExpiry.fields.type.literals, ...Event.cases.Policy.fields.type.literals, ...Event.cases.Role.fields.type.literals]),
    endpoint: Endpoint.make({ protocol: Scheme.tailscale, payload: Batch }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tailscale };
