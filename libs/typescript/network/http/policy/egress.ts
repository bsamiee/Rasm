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
        hosts: HostPattern.Text.pipe(Schema.Array, Schema.optionalKey),
        allowPrivate: withDefault(Schema.Boolean, false),
        allowedNetworks: Networks,
        blockedNetworks: Networks,
        redirects: withDefault(Schema.Natural, 0),
        crossOriginHeaders: withDefault(Schema.Array(Schema.String), ['accept', 'accept-language', 'content-encoding', 'content-language', 'content-type', 'range', 'user-agent']),
    }).check(
        Schema.makeFilter(({ allowedNetworks, blockedNetworks }) =>
            Array.cartesian(blockedNetworks, allowedNetworks)
                .filter(([blocked, allowed]) => IpNetwork.containsNetwork(blocked, allowed))
                .map(([blocked, allowed]) => `blocked network ${IpNetwork.format(blocked)} holds all of the allowed ${IpNetwork.format(allowed)}`)
                .at(0),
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

    readonly #hosts = this.hosts && Array.filterMap(this.hosts, HostPattern.parse);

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
            const target = yield* HostPattern.locate(url).pipe(
                Result.filterOrFail(({ host }) => host !== '.', Function.constVoid),
                Result.mapError(toHttpError({ _tag: 'DisallowedHost', host: url.hostname })),
            );
            yield* Result.liftPredicate(`${url.username}${url.password}`, String.isEmpty, toHttpError({ _tag: 'DisallowedCredentials' }));
            yield* Result.liftPredicate(target.port, (port) => this.ports?.includes(port) ?? port !== 0, toHttpError({ _tag: 'DisallowedPort', port: target.port }));
            yield* Result.liftPredicate(
                HostPattern.canonical(target.host),
                (name) => this.#hosts?.some((pattern) => pattern.matches(target)) ?? (this.allowPrivate || !reservedNames.test(name)),
                (host) => HttpError.of({ _tag: 'DisallowedHost', host }, url.host),
            );
            return yield* NetAddress.isIpAddress(target.host) ? Result.map(this.checkAddress(target.host, url.host), () => url) : Result.succeed(url);
        });
    }

    schema() {
        return Schema.URLFromString.check(Schema.makeFilter((url) => Result.match(this.check(url), { onSuccess: Function.constUndefined, onFailure: Struct.get('message') })));
    }

    client<E, R>(http: HttpClient.HttpClient.With<E, R>): HttpClient.HttpClient.With<E | HttpClientError.HttpClientError, R> {
        const hop = HttpClient.transform(http, (response, request) =>
            Effect.gen({ self: this }, function* () {
                const toInvalidUrlError = (cause: HttpError) => new HttpClientError.HttpClientError({ reason: new HttpClientError.InvalidUrlError({ request, cause, description: cause.message }) });
                const target = yield* request.pipe(
                    HttpClientRequest.toUrl,
                    Option.map((url) => this.check(url).pipe(Effect.fromResult, Effect.mapError(toInvalidUrlError))),
                    Effect.transposeOption,
                );
                const init = yield* Effect.serviceOption(FetchHttpClient.RequestInit);
                const received = yield* response.pipe(
                    Effect.provideService(FetchHttpClient.RequestInit, { ...Option.getOrUndefined(init), redirect: 'manual' }),
                    Effect.mapError((error) => (HttpClientError.isHttpClientError(error) && error.reason._tag === 'TransportError' && isHttpError(error.reason.cause) ? toInvalidUrlError(error.reason.cause) : error)),
                );
                return yield* target.pipe(
                    Option.filter((url) => String.isNonEmpty(received.url) && received.url !== Url.setHash(url, '').href),
                    Option.match({ onNone: () => Effect.succeed(received), onSome: (url) => HttpError.of({ _tag: 'DisallowedRedirect', location: received.url }, url.host).pipe(toInvalidUrlError, Effect.fail) }),
                );
            }),
        );
        return HttpClient.makeWith(
            Effect.fnUntraced({ self: this }, function* (prepared: Effect.Effect<HttpClientRequest.HttpClientRequest, E | HttpClientError.HttpClientError, R>) {
                const [firstRequest, hasLeftOrigin] = yield* Effect.all([prepared, Ref.make(false)]);
                const stripHeaders = Effect.fnUntraced({ self: this }, function* (request: HttpClientRequest.HttpClientRequest) {
                    const isCrossOrigin = yield* Ref.updateAndGet(hasLeftOrigin, (hasLeft) => hasLeft || originOf(request) !== originOf(firstRequest));
                    return isCrossOrigin ? HttpClientRequest.updateHeaders(request, (headers) => Headers.fromInput(Struct.pick(headers, this.#crossOriginHeaders))) : request;
                });
                const strippingClient = HttpClient.makeWith((next: Effect.Effect<HttpClientRequest.HttpClientRequest, E | HttpClientError.HttpClientError, R>) => hop.postprocess(Effect.flatMap(next, stripHeaders)), Effect.succeed);
                return yield* HttpClient.followRedirects(strippingClient, this.redirects).execute(firstRequest);
            }),
            hop.preprocess,
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isHttpError = Schema.is(HttpError);

const originOf = (request: HttpClientRequest.HttpClientRequest) => request.pipe(HttpClientRequest.toUrl, Option.map(Struct.get('origin')), Option.getOrUndefined);

const rangeOf = (address: NetAddress.IpAddress): string => {
    const range = ipaddr.parse(NetAddress.formatIp(address)).range();
    return range === 'unicast' && NetAddress.isIpv6Address(address) && !IpNetwork.contains(globalUnicast, address) ? 'reserved' : range;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { EgressPolicy };
