import { Effect, Schema } from 'effect';
import type { Host as Address, NetAddress } from 'effect/net';

// --- [TYPES] ---------------------------------------------------------------------------

type Forward = typeof ForwardSchema.Type;
type EndpointInput = typeof Endpoint.Encoded | typeof Endpoint.Type;

// --- [MODELS] --------------------------------------------------------------------------

const streamlocalFilter = Schema.makeFilter<NetAddress.UnixPathAddress>(({ path }) => /^\/(?:[^\0\p{Cs}]*[^\0/\p{Cs}])$/u.test(path), { expected: 'absolute Unix socket path' });
const explicitPortFilter = Schema.makeFilter<Address.HostPort>(({ port }) => port > 0, { expected: 'port greater than 0' });
const Streamlocal = Schema.UnixPathAddressFromString.check(streamlocalFilter);
const ExplicitHostPort = Schema.HostPortFromString.check(explicitPortFilter);
const Endpoint = Schema.Union([ExplicitHostPort, Streamlocal]);
const EndpointInputSchema = Schema.Union([ExplicitHostPort, Streamlocal, Schema.HostPort.check(explicitPortFilter), Schema.UnixPathAddress.check(streamlocalFilter)]);
const RemoteBindInputSchema = Schema.Union([Schema.HostPortFromString, Streamlocal, Schema.HostPort, Schema.UnixPathAddress.check(streamlocalFilter)]);
const ExplicitHostPortInputSchema = Schema.Union([ExplicitHostPort, Schema.HostPort.check(explicitPortFilter)]);
const ForwardSchema = Schema.TaggedUnion({
    Local: { bind: Endpoint, connect: Endpoint },
    Remote: { bind: Schema.Union([Schema.HostPortFromString, Streamlocal]), connect: Endpoint },
    Dynamic: { bind: ExplicitHostPort },
});
const decodeEndpoint = Schema.decodeEffect(EndpointInputSchema);
const decodeRemoteBind = Schema.decodeEffect(RemoteBindInputSchema);
const decodeExplicitHostPort = Schema.decodeEffect(ExplicitHostPortInputSchema);
const Forward = Object.assign(ForwardSchema, {
    local: (bind: EndpointInput, connect: EndpointInput) => Effect.map(Effect.all({ bind: decodeEndpoint(bind), connect: decodeEndpoint(connect) }), (pair) => ({ _tag: 'Local' as const, ...pair })),
    remote: (bind: EndpointInput, connect: EndpointInput) => Effect.map(Effect.all({ bind: decodeRemoteBind(bind), connect: decodeEndpoint(connect) }), (pair) => ({ _tag: 'Remote' as const, ...pair })),
    dynamic: (bind: typeof ExplicitHostPort.Encoded | typeof ExplicitHostPort.Type) => Effect.map(decodeExplicitHostPort(bind), (decoded) => ({ _tag: 'Dynamic' as const, bind: decoded })),
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Forward };
