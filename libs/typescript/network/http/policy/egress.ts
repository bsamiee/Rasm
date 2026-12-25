import { Array, type Config, Effect, Function, Layer, Match, Option, Record, Result, Schema, String, Struct } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientError, HttpClientRequest, Url } from 'effect/http';
import { Host, IpNetwork, NetAddress } from 'effect/net';
import ipaddr from 'ipaddr.js';
import { defaultField } from '#/default-field';
import { HttpError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const defaultPorts = { 'http:': 80, 'https:': 443, 'ws:': 80, 'wss:': 443 } as const;
const globalUnicast = IpNetwork.fromStringUnsafe('2000::/3');
const reservedNames = /(?:^|\.)(?:internal|local|localhost)$/v;
const bracketed = /^\[(?<address>.+)\]$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const HostPattern = Schema.String.check(Schema.makeFilter((pattern) => Result.isSuccess(parsePattern(pattern)), { expected: 'host, or domain with leading dot matching subdomains only' }));

class Egress extends Schema.Class<Egress, { readonly brand: unique symbol }>('Egress')({
    protocols: defaultField(Schema.NonEmptyArray(Schema.Literals(Record.keys(defaultPorts))), ['https:']),
    ports: Schema.Port.pipe(Schema.NonEmptyArray, Schema.optionalKey),
    hosts: HostPattern.pipe(Schema.Array, Schema.optionalKey),
    allowPrivate: defaultField(Schema.Boolean, false),
    blockedNetworks: defaultField(Schema.Array(Schema.IpNetworkFromString), []),
    redirects: defaultField(Schema.Natural, 0),
}) {
    static readonly publicOnly = Egress.make({});

    static readonly permissive = Egress.make({ protocols: ['https:', 'http:'], allowPrivate: true });

    static readonly layer = (policy: ConstructorParameters<typeof Egress>[0]): Layer.Layer<HttpClient.HttpClient, never, HttpClient.HttpClient> =>
        Layer.effect(
            HttpClient.HttpClient,
            HttpClient.HttpClient.useSync((http) => Egress.make(policy).client(http)),
        );

    static readonly layerConfig = (policy: Config.Config<Egress>): Layer.Layer<HttpClient.HttpClient, Config.ConfigError, HttpClient.HttpClient> => policy.pipe(Effect.map(Egress.layer), Layer.unwrap);

    readonly #hosts = this.hosts && Array.filterMap(this.hosts, parsePattern);

    allows(address: NetAddress.IpAddress): boolean {
        const held = NetAddress.toCanonical(address);
        return (
            !this.blockedNetworks.some((network) => IpNetwork.contains(network, held) || IpNetwork.contains(network, address)) &&
            (this.allowPrivate || (ipaddr.parse(NetAddress.formatIp(held)).range() === 'unicast' && NetAddress.match(held, { onIpv4: Function.constTrue, onIpv6: (v6) => IpNetwork.contains(globalUnicast, v6) })))
        );
    }

    check(url: URL): Result.Result<URL, HttpError> {
        return Result.gen(this, function* () {
            const protocol = yield* Result.fromNullishOr(
                this.protocols.find((allowed) => allowed === url.protocol),
                () => HttpError.of({ _tag: 'Protocol', protocol: url.protocol }, url.host),
            );
            const { host, port } = yield* Host.hostPortFromString(`${url.hostname}:${String.isNonEmpty(url.port) ? url.port : defaultPorts[protocol]}`).pipe(
                Result.filterOrFail((parsed) => parsed.host !== '.', Function.constVoid),
                Result.mapError(() => HttpError.of({ _tag: 'Host', host: url.hostname }, url.host)),
            );
            const name = canonical(host);
            const refusals: readonly (readonly [boolean, HttpError['reason']])[] = [
                [String.isNonEmpty(url.username) || String.isNonEmpty(url.password), { _tag: 'Credentials' }],
                [!(this.ports?.includes(port) ?? port !== 0), { _tag: 'Port', port }],
                [this.#hosts?.some((allowed) => (allowed.startsWith('.') ? name.endsWith(allowed) : name === allowed)) === false, { _tag: 'Host', host: name }],
                [Host.isDomainName(host) && !this.allowPrivate && reservedNames.test(name), { _tag: 'Host', host: name }],
                [NetAddress.isIpAddress(host) && !this.allows(host), { _tag: 'Address', address: name }],
            ];
            return yield* Option.match(
                Array.findFirst(refusals, ([refused]) => refused),
                { onNone: () => Result.succeed(url), onSome: ([, reason]) => Result.fail(HttpError.of(reason, url.host)) },
            );
        });
    }

    schema() {
        return Schema.URLFromString.check(Schema.makeFilter((url) => Result.match(this.check(url), { onSuccess: Function.constUndefined, onFailure: Struct.get('message') })));
    }

    client<E, R>(http: HttpClient.HttpClient.With<E, R>): HttpClient.HttpClient.With<E | HttpClientError.HttpClientError, R> {
        const hop = HttpClient.transform(http, (response, request) =>
            Effect.gen({ self: this }, function* () {
                const refused = (cause: HttpError) => new HttpClientError.HttpClientError({ reason: new HttpClientError.InvalidUrlError({ request, cause, description: cause.message }) });
                const target = yield* request.pipe(
                    HttpClientRequest.toUrl,
                    Option.map((url) => this.check(url).pipe(Effect.fromResult, Effect.mapError(refused))),
                    Effect.transposeOption,
                );
                const init = yield* Effect.serviceOption(FetchHttpClient.RequestInit);
                const answer = yield* response.pipe(
                    Effect.provideService(FetchHttpClient.RequestInit, { ...Option.getOrUndefined(init), redirect: 'manual' }),
                    Effect.mapError((error) => (HttpClientError.isHttpClientError(error) && error.reason._tag === 'TransportError' && isHttpError(error.reason.cause) ? refused(error.reason.cause) : error)),
                );
                return yield* target.pipe(
                    Option.filter((url) => String.isNonEmpty(answer.url) && answer.url !== Url.setHash(url, '').href),
                    Option.match({ onNone: () => Effect.succeed(answer), onSome: (url) => HttpError.of({ _tag: 'Redirect', location: answer.url }, url.host).pipe(refused, Effect.fail) }),
                );
            }),
        );
        return this.redirects > 0 ? HttpClient.followRedirects(hop, this.redirects) : hop;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isHttpError = Schema.is(HttpError);

const parsePattern = (pattern: string): Result.Result<string, unknown> => {
    const dot = pattern.startsWith('.') ? '.' : '';
    return Host.hostFromString(pattern.slice(dot.length).replace(bracketed, '$<address>')).pipe(
        Result.filterOrFail((host) => host !== '.' && (Host.isDomainName(host) || dot === ''), Function.constVoid),
        Result.map((host) => `${dot}${canonical(host)}`),
    );
};

const canonical = (host: Host.Host) =>
    Host.formatHost(
        Match.value(host).pipe(
            Match.when(Host.isDomainName, Host.toRelative),
            Match.when(NetAddress.isIpAddress, (address) => NetAddress.toCanonical(address)),
            Match.orElse(Function.identity<Host.Host>),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Egress };
