import { Array, type Config, Effect, Function, Layer, Option, Ref, Result, Schema, String, Struct } from 'effect';
import { FetchHttpClient, Headers, HttpClient, HttpClientError, HttpClientRequest, Url } from 'effect/http';
import { IpNetwork, NetAddress } from 'effect/net';
import ipaddr from 'ipaddr.js';
import { HttpError } from '#/errors';
import { HostPattern } from '#/policy/host-pattern';
import { withDefault } from '#/with-default';

// --- [VALUES] --------------------------------------------------------------------------

const globalUnicast = IpNetwork.fromStringUnsafe('2000::/3');
const reservedNames = /(?:^|\.)(?:internal|local|localhost|home\.arpa)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Networks = withDefault(Schema.Array(Schema.IpNetworkFromString), []);

class EgressPolicy extends Schema.Class<EgressPolicy, { readonly brand: unique symbol }>('EgressPolicy')(
    Schema.Struct({
        protocols: withDefault(Schema.NonEmptyArray(Schema.Literals(['https:', 'http:', 'wss:', 'ws:'])), ['https:']),
        ports: Schema.Port.pipe(Schema.NonEmptyArray, Schema.optionalKey),
        hosts: HostPattern.Hosts,
        allowPrivate: withDefault(Schema.Boolean, false),
        allowedNetworks: Networks,
        blockedNetworks: Networks,
        redirects: withDefault(Schema.Natural, 0),
        crossOriginHeaders: withDefault(Schema.Array(Schema.String), ['accept', 'accept-language', 'content-encoding', 'content-language', 'content-type', 'range', 'user-agent']),
    }).check(
        Schema.makeFilter(({ allowedNetworks, blockedNetworks }) =>
            Array.findFirst(blockedNetworks, (blocked) => Array.findFirst(allowedNetworks, (allowed) => IpNetwork.containsNetwork(blocked, allowed)).pipe(Option.map((allowed) => `blocked network ${IpNetwork.format(blocked)} holds all of the allowed ${IpNetwork.format(allowed)}`))).pipe(Option.getOrUndefined),
        ),
    ),
) {
    static readonly publicOnly = EgressPolicy.make({});

    static readonly permissive = EgressPolicy.make({ protocols: ['https:', 'http:'], allowPrivate: true });

    static readonly layer = (policy: ConstructorParameters<typeof EgressPolicy>[0]): Layer.Layer<HttpClient.HttpClient, never, HttpClient.HttpClient> =>
        Layer.effect(
            HttpClient.HttpClient,
            HttpClient.HttpClient.useSync((http) => EgressPolicy.make(policy).client(http)),
        );

    static readonly layerConfig = (policy: Config.Config<EgressPolicy>): Layer.Layer<HttpClient.HttpClient, Config.ConfigError, HttpClient.HttpClient> => policy.pipe(Effect.map(EgressPolicy.layer), Layer.unwrap);

    readonly #protocols: ReadonlySet<string> = new Set(this.protocols);

    readonly #matchesHost = this.hosts && HostPattern.compile(this.hosts);

    readonly #crossOriginHeaders: readonly string[] = this.crossOriginHeaders.map(String.toLowerCase);

    checkAddress(address: NetAddress.IpAddress, subject: string = NetAddress.formatIp(address)): Result.Result<NetAddress.IpAddress, HttpError> {
        const canonicalAddress = NetAddress.toCanonical(address);
        const findNetwork = (networks: EgressPolicy['blockedNetworks']) => Array.findFirst(networks, (network) => IpNetwork.contains(network, canonicalAddress) || IpNetwork.contains(network, address));
        return findNetwork(this.blockedNetworks).pipe(
            Option.map(IpNetwork.format),
            Option.orElse(() => Option.liftPredicate(rangeOf(canonicalAddress), (range) => range !== 'unicast' && !this.allowPrivate && Option.isNone(findNetwork(this.allowedNetworks)))),
            Option.match({ onNone: () => Result.succeed(address), onSome: (range) => Result.fail(HttpError.of({ _tag: 'DisallowedAddress', address: NetAddress.formatIp(canonicalAddress), range }, subject)) }),
        );
    }

    check(url: URL): Result.Result<URL, HttpError> {
        const toHttpError = (reason: HttpError['reason']) => () => HttpError.of(reason, url.host);
        return Result.gen(this, function* () {
            yield* Result.liftPredicate(url.protocol, (protocol) => this.#protocols.has(protocol), toHttpError({ _tag: 'DisallowedProtocol', protocol: url.protocol }));
            const target = yield* HostPattern.locate(url).pipe(Result.mapError(toHttpError({ _tag: 'DisallowedHost', host: url.hostname })));
            yield* Result.liftPredicate(`${url.username}${url.password}`, String.isEmpty, toHttpError({ _tag: 'DisallowedCredentials' }));
            yield* Result.liftPredicate(target.port, (port) => this.ports?.includes(port) ?? port !== 0, toHttpError({ _tag: 'DisallowedPort', port: target.port }));
            yield* Result.liftPredicate(
                target.name,
                (name) => this.#matchesHost?.(target) ?? (this.allowPrivate || !reservedNames.test(name)),
                (host) => HttpError.of({ _tag: 'DisallowedHost', host }, url.host),
            );
            return yield* NetAddress.isIpAddress(target.host) ? Result.map(this.checkAddress(target.host, url.host), () => url) : Result.succeed(url);
        });
    }

    schema() {
        return Schema.URLFromString.check(Schema.makeFilter((url) => Result.match(this.check(url), { onSuccess: Function.constUndefined, onFailure: Struct.get('message') })));
    }

    client<E, R>(http: HttpClient.HttpClient.With<E, R>): HttpClient.HttpClient.With<E | HttpClientError.HttpClientError, R> {
        return HttpClient.makeWith(
            Effect.fnUntraced({ self: this }, function* (prepared: Effect.Effect<HttpClientRequest.HttpClientRequest, E, R>) {
                const [first, hasLeftOrigin, init] = yield* Effect.all([prepared, Ref.make(false), Effect.serviceOption(FetchHttpClient.RequestInit)]);
                const original = Option.getOrUndefined(HttpClientRequest.toUrl(first));
                const hop = Effect.fnUntraced({ self: this }, function* (next: Effect.Effect<HttpClientRequest.HttpClientRequest>) {
                    const incoming = yield* next;
                    const url = incoming === first ? original : Option.getOrUndefined(HttpClientRequest.toUrl(incoming));
                    const crossed = yield* Ref.updateAndGet(hasLeftOrigin, (left) => left || url?.origin !== original?.origin);
                    const request = crossed ? HttpClientRequest.updateHeaders(incoming, (headers) => Headers.fromInput(Struct.pick(headers, this.#crossOriginHeaders))) : incoming;
                    const invalid = (cause: HttpError) => new HttpClientError.HttpClientError({ reason: new HttpClientError.InvalidUrlError({ request, cause, description: cause.message }) });
                    yield* url === undefined ? Effect.void : Effect.mapError(Effect.fromResult(this.check(url)), invalid);
                    const received = yield* http.postprocess(Effect.succeed(request)).pipe(
                        Effect.provideService(FetchHttpClient.RequestInit, { ...Option.getOrUndefined(init), redirect: 'manual' }),
                        Effect.mapError((error) => (HttpClientError.isHttpClientError(error) && error.reason._tag === 'TransportError' && isHttpError(error.reason.cause) ? invalid(error.reason.cause) : error)),
                    );
                    return yield* url !== undefined && String.isNonEmpty(received.url) && received.url !== Url.setHash(url, '').href ? Effect.fail(invalid(HttpError.of({ _tag: 'DisallowedRedirect', location: received.url }, url.host))) : Effect.succeed(received);
                });
                return yield* HttpClient.followRedirects(HttpClient.makeWith(hop, Effect.succeed), this.redirects).execute(first);
            }),
            http.preprocess,
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isHttpError = Schema.is(HttpError);

const rangeOf = (address: NetAddress.IpAddress): string => {
    const range = ipaddr.parse(NetAddress.formatIp(address)).range();
    return range === 'unicast' && NetAddress.isIpv6Address(address) && !IpNetwork.contains(globalUnicast, address) ? 'reserved' : range;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { EgressPolicy };
