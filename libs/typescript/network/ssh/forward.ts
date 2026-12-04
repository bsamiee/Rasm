import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Forward = typeof Forward.Type;

// --- [MODELS] --------------------------------------------------------------------------

const Streamlocal = Schema.UnixPathAddressFromString.check(Schema.makeFilter(({ path }) => /^\/[^\0]+$/u.test(path), { expected: 'absolute Unix socket path' }));
const ExplicitHostPort = Schema.HostPortFromString.check(Schema.makeFilter(({ port }) => port > 0, { expected: 'port greater than 0' }));
const Endpoint = Schema.Union([ExplicitHostPort, Streamlocal]);
const Forward = Schema.TaggedUnion({
    Local: { bind: Endpoint, connect: Endpoint },
    Remote: { bind: Schema.Union([Schema.HostPortFromString, Streamlocal]), connect: Endpoint },
    Dynamic: { bind: ExplicitHostPort },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Forward };
