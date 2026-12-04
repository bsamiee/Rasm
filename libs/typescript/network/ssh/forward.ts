import { Match, Predicate, Schema } from 'effect';
import { Host as Address } from 'effect/net';

// --- [TYPES] ---------------------------------------------------------------------------

type Forward = typeof ForwardSchema.Type;
type EndpointInput = typeof Endpoint.Encoded | typeof Endpoint.Type;

// --- [MODELS] --------------------------------------------------------------------------

const Streamlocal = Schema.UnixPathAddressFromString.check(Schema.makeFilter(({ path }) => /^\/(?:[^\0\p{Cs}]*[^\0/\p{Cs}])$/u.test(path), { expected: 'absolute Unix socket path' }));
const ExplicitHostPort = Schema.HostPortFromString.check(Schema.makeFilter(({ port }) => port > 0, { expected: 'port greater than 0' }));
const Endpoint = Schema.Union([ExplicitHostPort, Streamlocal]);
const ForwardSchema = Schema.TaggedUnion({
    Local: { bind: Endpoint, connect: Endpoint },
    Remote: { bind: Schema.Union([Schema.HostPortFromString, Streamlocal]), connect: Endpoint },
    Dynamic: { bind: ExplicitHostPort },
});
const Forward = Object.assign(ForwardSchema, {
    local: (bind: EndpointInput, connect: EndpointInput) => decodeLocal({ _tag: 'Local', bind: formatEndpoint(bind), connect: formatEndpoint(connect) }),
    remote: (bind: EndpointInput, connect: EndpointInput) => decodeRemote({ _tag: 'Remote', bind: formatEndpoint(bind), connect: formatEndpoint(connect) }),
    dynamic: (bind: string | Address.HostPort) => decodeDynamic({ _tag: 'Dynamic', bind: formatEndpoint(bind) }),
} as const);

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatEndpoint = (input: EndpointInput): string => (Predicate.isString(input) ? input : Match.valueTags(input, { HostPort: Address.formatHostPort, UnixPathAddress: ({ path }) => path }));
const decodeLocal = Schema.decodeEffect(ForwardSchema.cases.Local);
const decodeRemote = Schema.decodeEffect(ForwardSchema.cases.Remote);
const decodeDynamic = Schema.decodeEffect(ForwardSchema.cases.Dynamic);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Forward };
