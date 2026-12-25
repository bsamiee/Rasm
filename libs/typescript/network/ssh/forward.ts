import { Effect, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Streamlocal = Schema.UnixPathAddressFromString.check(Schema.makeFilter(({ path }) => path.startsWith('/') && !path.endsWith('/') && !path.includes('\0') && path.isWellFormed(), { expected: 'absolute Unix socket path' }));
const DialedPort = Schema.HostPortFromString.check(Schema.makeFilter(({ port }) => port > 0, { expected: 'port greater than 0' }));
const Listener = Schema.Union([Schema.HostPortFromString, Streamlocal, Schema.toType(Schema.HostPortFromString), Schema.toType(Streamlocal)]).pipe(Schema.withDecodingDefaultKey(Effect.succeed('127.0.0.1:0')));
const DialTarget = Schema.Union([DialedPort, Streamlocal, Schema.toType(DialedPort), Schema.toType(Streamlocal)]);

const Forward = Schema.TaggedUnion({ Local: { bind: Listener, connect: DialTarget }, Remote: { bind: Listener, connect: DialTarget }, Dynamic: { bind: Schema.Union([DialedPort, Schema.toType(DialedPort)]) } });

type Forward = typeof Forward.Type;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Forward };
