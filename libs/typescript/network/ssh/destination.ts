import { Duration, Effect, flow, Schema } from 'effect';
import { SshCertificate } from '#/certificate';
import { SshKey } from '#/key';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_INT32 = 2_147_483_647;

// --- [TYPES] ---------------------------------------------------------------------------

const ConfigToken = Schema.NonEmptyString.check(Schema.isPattern(/^(?![#=~])[^\p{Cs}\0\n\r"$%'\\]+$/v));
const PrivateKeyText = Schema.String.check(Schema.makeFilter((text) => text.trim() !== '' && !text.includes('\0'), { expected: 'private key text' }));
const PositivePort = Schema.Port.check(Schema.isGreaterThan(0));
const Seconds = Schema.Union([Schema.DurationFromString, Schema.DurationFromMillis]).check(Schema.makeFilter(flow(Duration.toSeconds, Number.isInteger), { expected: 'whole seconds' }), Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.seconds(1), maximum: Duration.seconds(MAX_INT32) }));
const Key = Schema.Union([SshKey.Line, Schema.toType(SshKey)]);
const Certificate = Schema.Union([SshCertificate.Line, Schema.instanceOf(SshCertificate)]);
const address = { host: Schema.Union([Schema.IpAddressFromString, Schema.DomainNameFromString]), port: Schema.OptionFromOptionalKey(PositivePort) };
const endpoint = {
    name: Schema.String.check(Schema.isPattern(/^\w[\w\-.]*$/v)),
    host: Schema.OptionFromOptionalKey(address.host),
    port: address.port,
    user: Schema.OptionFromOptionalKey(ConfigToken),
    identity: Schema.OptionFromOptionalKey(
        Schema.TaggedUnion({
            File: { paths: Schema.NonEmptyArray(ConfigToken), certificate: Schema.OptionFromOptionalKey(ConfigToken) },
            PrivateKey: { key: Schema.Union([Schema.RedactedFromValue(PrivateKeyText), Schema.Redacted(PrivateKeyText)]), certificate: Schema.OptionFromOptionalKey(Certificate) },
            Agent: { socket: Schema.OptionFromOptionalKey(ConfigToken), key: Schema.OptionFromOptionalKey(Schema.Union([Key, Certificate])), forwarded: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))) },
            None: {},
        }),
    ),
    trust: Schema.OptionFromOptionalKey(Schema.TaggedUnion({ HostKeys: { keys: Schema.NonEmptyArray(Key) }, CertAuthority: { keys: Schema.NonEmptyArray(Key) }, KnownHosts: { files: Schema.NonEmptyArray(ConfigToken) }, AcceptNew: { knownHosts: Schema.OptionFromOptionalKey(ConfigToken) } })),
};
const Route = Schema.TaggedUnion({ Direct: { preferred: Schema.Array(Schema.Struct({ ...address, timeout: Seconds })) }, Jump: { hops: Schema.NonEmptyArray(Schema.Struct(endpoint)) }, ProxyCommand: { command: Schema.NonEmptyArray(Schema.NonEmptyString.check(Schema.isPattern(/^[^\p{Cs}\0\n\r]+$/v))) } });

class Destination extends Schema.Class<Destination, { readonly brand: unique symbol }>('Destination')({
    ...endpoint,
    config: Schema.Array(Schema.NonEmptyString.check(Schema.isPattern(/^[^\p{Cs}\0\n\r"$%'\\]+$/v))).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    route: Route.pipe(Schema.withDecodingDefaultKey(Effect.succeed<typeof Route.Encoded>({ _tag: 'Direct', preferred: [] }))),
    persist: Seconds.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(Duration.minutes(5)))),
    keepalive: Schema.OptionFromOptionalKey(Schema.Struct({ interval: Seconds, count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: MAX_INT32 })) })),
    timeout: Schema.OptionFromOptionalKey(Seconds),
    compression: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    refusedEnv: Schema.Literals(['expose', 'fail']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('expose'))),
    shell: Schema.Literals(['posix', 'powershell']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('posix'))),
}) {
    static readonly ConfigToken = ConfigToken;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Destination };
