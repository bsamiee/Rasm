import { Array, Data, Effect, Function, Match, Option, Result, Schema, String, Struct } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientError, HttpClientRequest, Url } from 'effect/http';
import { Host, IpNetwork, NetAddress } from 'effect/net';
import ipaddr from 'ipaddr.js';
import { EgressError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const defaultPorts = { 'http:': 80, 'https:': 443, 'ws:': 80, 'wss:': 443 } as const;
const globalUnicast = IpNetwork.fromStringUnsafe('2000::/3');

// --- [MODELS] --------------------------------------------------------------------------

class Egress extends Data.Class<{
    readonly protocols: readonly (keyof typeof defaultPorts)[];
    readonly ports: readonly number[] | undefined;
    readonly hosts: readonly { readonly host: string; readonly subdomains: boolean }[] | undefined;
    readonly allowPrivate: boolean;
    readonly blockedNetworks: readonly IpNetwork.IpNetwork[];
    readonly redirects: number;
}> {
    // --- [CONSTRUCTORS]

    static make({
        protocols = ['https:'],
        ports,
        hosts,
        allowPrivate = false,
        blockedNetworks = [],
        redirects = 0,
    }: { readonly [K in 'protocols' | 'ports' | 'allowPrivate' | 'redirects']?: Egress[K] | undefined } & { readonly hosts?: readonly string[] | undefined; readonly blockedNetworks?: readonly IpNetwork.IpNetworkInput[] | undefined } = {}) {
        return new Egress({
            protocols,
            ports,
            hosts: hosts?.map((entry) => ({ host: canonical(Host.hostFromStringUnsafe(entry.replace(/^\./u, ''))), subdomains: entry.startsWith('.') })),
            allowPrivate,
            blockedNetworks: Array.map(blockedNetworks, IpNetwork.fromInputUnsafe),
            redirects,
        });
    }

    static readonly publicOnly = Egress.make();

    static readonly permissive = Egress.make({ protocols: ['https:', 'http:'], allowPrivate: true });

    // --- [OPERATIONS]

    admits(address: NetAddress.IpAddress): boolean {
        const held = NetAddress.toCanonical(address);
        return (
            !this.blockedNetworks.some((network) => IpNetwork.contains(network, held) || IpNetwork.contains(network, address)) &&
            (this.allowPrivate || (ipaddr.parse(NetAddress.formatIp(held)).range() === 'unicast' && NetAddress.match(held, { onIpv4: Function.constTrue, onIpv6: (v6) => IpNetwork.contains(globalUnicast, v6) })))
        );
    }

    check(url: URL): Result.Result<URL, EgressError> {
        return Result.gen(this, function* () {
            const protocol = yield* Result.fromNullishOr(
                this.protocols.find((allowed) => allowed === url.protocol),
                () => EgressError.of({ _tag: 'Protocol', protocol: url.protocol }, url.host),
            );
            const { host, port } = yield* Host.hostPortFromString(`${url.hostname}:${String.isNonEmpty(url.port) ? url.port : defaultPorts[protocol]}`).pipe(
                Result.filterOrFail((parsed) => parsed.host !== '.', Function.constVoid),
                Result.mapError(() => EgressError.of({ _tag: 'Host', host: url.hostname }, url.host)),
            );
            const name = canonical(host);
            const refusals: readonly (readonly [boolean, EgressError['reason']])[] = [
                [String.isNonEmpty(url.username) || String.isNonEmpty(url.password), { _tag: 'Credentials' }],
                [!(this.ports?.includes(port) ?? port !== 0), { _tag: 'Port', port }],
                [this.hosts?.some((allowed) => (allowed.subdomains ? name.endsWith(`.${allowed.host}`) : name === allowed.host)) === false, { _tag: 'Host', host: name }],
                [Host.isDomainName(host) && !this.allowPrivate && ['localhost', 'local', 'internal'].some((reserved) => name === reserved || name.endsWith(`.${reserved}`)), { _tag: 'Host', host: name }],
                [NetAddress.isIpAddress(host) && !this.admits(host), { _tag: 'Address', address: name }],
            ];
            return yield* Option.match(
                Array.findFirst(refusals, ([refused]) => refused),
                { onNone: () => Result.succeed(url), onSome: ([, reason]) => Result.fail(EgressError.of(reason, url.host)) },
            );
        });
    }

    schema() {
        return Schema.URLFromString.check(Schema.makeFilter((url) => Result.match(this.check(url), { onSuccess: Function.constUndefined, onFailure: Struct.get('message') })));
    }

    client<E, R>(http: HttpClient.HttpClient.With<E, R>): HttpClient.HttpClient.With<E | HttpClientError.HttpClientError, R> {
        const hop = HttpClient.transform(http, (response, request) =>
            Effect.gen({ self: this }, function* () {
                const refused = (cause: EgressError) => new HttpClientError.HttpClientError({ reason: new HttpClientError.InvalidUrlError({ request, cause, description: cause.message }) });
                const target = yield* request.pipe(
                    HttpClientRequest.toUrl,
                    Option.map((url) => this.check(url).pipe(Effect.fromResult, Effect.mapError(refused))),
                    Effect.transposeOption,
                );
                const init = yield* Effect.serviceOption(FetchHttpClient.RequestInit);
                const answer = yield* response.pipe(
                    Effect.provideService(FetchHttpClient.RequestInit, { ...Option.getOrUndefined(init), redirect: 'manual' }),
                    Effect.mapError((error) => (HttpClientError.isHttpClientError(error) && error.reason._tag === 'TransportError' && Schema.is(EgressError)(error.reason.cause) ? refused(error.reason.cause) : error)),
                );
                return yield* target.pipe(
                    Option.filter((url) => String.isNonEmpty(answer.url) && answer.url !== Url.setHash(url, '').href),
                    Option.match({ onNone: () => Effect.succeed(answer), onSome: (url) => EgressError.of({ _tag: 'Redirect', location: answer.url }, url.host).pipe(refused, Effect.fail) }),
                );
            }),
        );
        return this.redirects > 0 ? HttpClient.followRedirects(hop, this.redirects) : hop;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
