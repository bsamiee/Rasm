import { Schema } from 'effect';
import type { Host, NetAddress } from 'effect/net';

// --- [TYPES] ---------------------------------------------------------------------------

type Forward = typeof ForwardUnion.Type;
type EndpointInput = string | Host.HostPort | NetAddress.UnixPathAddress;

// --- [MODELS] --------------------------------------------------------------------------

const Streamlocal = Schema.UnixPathAddressFromString.check(Schema.makeFilter(({ path }) => path.startsWith('/') && !path.endsWith('/') && !path.includes('\0') && path.isWellFormed(), { expected: 'absolute Unix socket path' }));
const ExplicitHostPort = Schema.HostPortFromString.check(Schema.makeFilter(({ port }) => port > 0, { expected: 'port greater than 0' }));
const Endpoint = Schema.Union([ExplicitHostPort, Streamlocal]);
const ForwardUnion = Schema.TaggedUnion({
    Local: { bind: Endpoint, connect: Endpoint },
    Remote: { bind: Schema.Union([Schema.HostPortFromString, Streamlocal]), connect: Endpoint },
    Dynamic: { bind: ExplicitHostPort },
});
const accept = <S extends Schema.Top & { readonly DecodingServices: never; readonly EncodingServices: never }>(schema: S) => Schema.Union([schema, Schema.toType(schema)]);
const decodeLocal = Schema.decodeEffect(ForwardUnion.cases.Local.mapFields(({ _tag, bind, connect }) => ({ _tag, bind: accept(bind), connect: accept(connect) })));
const decodeRemote = Schema.decodeEffect(ForwardUnion.cases.Remote.mapFields(({ _tag, bind, connect }) => ({ _tag, bind: accept(bind), connect: accept(connect) })));
const decodeDynamic = Schema.decodeEffect(ForwardUnion.cases.Dynamic.mapFields(({ _tag, bind }) => ({ _tag, bind: accept(bind) })));
const Forward = Object.assign(ForwardUnion, {
    local: (bind: EndpointInput, connect: EndpointInput) => decodeLocal({ _tag: 'Local', bind, connect }),
    remote: (bind: EndpointInput, connect: EndpointInput) => decodeRemote({ _tag: 'Remote', bind, connect }),
    dynamic: (bind: string | Host.HostPort) => decodeDynamic({ _tag: 'Dynamic', bind }),
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Forward };
