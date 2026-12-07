import { Array, Data, Effect, Function, Match, Option, Predicate, type Record, Result, Schema, String, Struct } from 'effect';
import { AddressResolver, Dns, Host, IpNetwork, NetAddress } from 'effect/net';
import { WebhookError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ipv6GlobalUnicast = IpNetwork.fromStringUnsafe('2000::/3');
const reservedIpv4 = Array.map(['0.0.0.0/8', '100.64.0.0/10', '192.0.0.0/24', '192.0.2.0/24', '192.88.99.0/24', '198.18.0.0/15', '198.51.100.0/24', '203.0.113.0/24', '240.0.0.0/4'], IpNetwork.fromStringUnsafe);
const reservedIpv6 = Array.map(['2001::/23', '2001:db8::/32', '2002::/16', '3fff::/20'], IpNetwork.fromStringUnsafe);
const defaultPorts: Record.ReadonlyRecord<string, number> = { 'http:': 80, 'https:': 443, 'ws:': 80, 'wss:': 443 };
const privateHosts = ['localhost', 'local', 'internal'] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Destination extends Data.Class<{
    readonly protocols: readonly string[];
    readonly allowPrivate: boolean;
    readonly ports: readonly number[] | undefined;
    readonly allowedHosts: readonly string[] | undefined;
    readonly blockedNetworks: readonly IpNetwork.IpNetwork[];
}> {
    // --- [CONSTRUCTORS]

    static make(options: { readonly [K in 'protocols' | 'allowPrivate' | 'ports' | 'allowedHosts']?: Destination[K] | undefined } & { readonly blockedNetworks?: readonly IpNetwork.IpNetworkInput[] | undefined } = {}) {
        return new Destination({
            protocols: Array.map(options.protocols ?? ['https:'], (protocol) => String.toLowerCase(String.trim(protocol)).replace(/:?$/u, ':')),
            allowPrivate: options.allowPrivate ?? false,
            ports: options.ports === undefined ? undefined : [...options.ports],
            allowedHosts:
                options.allowedHosts === undefined
                    ? undefined
                    : Array.filterMap(options.allowedHosts, (entry) => {
                          const text = String.trim(entry);
                          const wildcard = text.startsWith('.');
                          return parseHost(wildcard ? text.slice(1) : text).pipe(
                              Result.filterOrFail((host) => !wildcard || Host.isDomainName(host), Function.constVoid),
                              Result.map((host) => (NetAddress.isScopedIpv6Literal(host) ? host : `${wildcard ? '.' : ''}${canonicalHost(host)}`)),
                          );
                      }),
            blockedNetworks: Array.map(options.blockedNetworks ?? [], IpNetwork.fromInputUnsafe),
        });
    }

    static readonly publicOnly = Destination.make();

    static readonly permissive = Destination.make({ protocols: ['https:', 'http:'], allowPrivate: true });

    // --- [OPERATIONS]

    isBlockedAddress(address: NetAddress.IpAddress): boolean {
        const canonical = NetAddress.toCanonical(address);
        return (
            this.blockedNetworks.some((network) => IpNetwork.contains(network, canonical) || (canonical !== address && IpNetwork.contains(network, address))) ||
            (!this.allowPrivate &&
                NetAddress.match(canonical, {
                    onIpv4: (v4) => !NetAddress.isUnicast(v4) || NetAddress.isLoopback(v4) || NetAddress.isLinkLocal(v4) || NetAddress.isPrivate(v4) || reservedIpv4.some(IpNetwork.contains(v4)),
                    onIpv6: (v6) => !IpNetwork.contains(ipv6GlobalUnicast, v6) || reservedIpv6.some(IpNetwork.contains(v6)),
                }))
        );
    }

    checkUrl(input: string | URL): Result.Result<URL, WebhookError> {
        return Result.map(this.#inspect(input), Struct.get('url'));
    }

    resolve(input: string | URL): Effect.Effect<URL, WebhookError> {
        return Effect.gen({ self: this }, function* () {
            const { url, port, domain } = yield* Effect.fromResult(this.#inspect(input));
            return yield* Option.fromUndefinedOr(domain).pipe(
                Option.filter(() => !(this.allowPrivate && this.blockedNetworks.length === 0)),
                Option.match({
                    onNone: () => Effect.succeed(url),
                    onSome: (hostname) => this.#verifyResolvedDomain(url, port, hostname),
                }),
            );
        }).pipe(Effect.withSpan('Webhook.destination'));
    }

    #verifyResolvedDomain(url: URL, port: number | undefined, domain: Host.DomainName): Effect.Effect<URL, WebhookError> {
        return Effect.gen({ self: this }, function* () {
            const addresses = yield* Match.value({ dns: Option.getOrUndefined(yield* Effect.serviceOption(Dns.Dns)), resolver: Option.getOrUndefined(yield* Effect.serviceOption(AddressResolver.AddressResolver)) }).pipe(
                Match.when({ dns: Match.defined }, ({ dns }) => dns.lookup(domain)),
                Match.when({ resolver: Match.defined }, ({ resolver }) => Effect.map(resolver.resolve({ host: domain, port: port ?? 443 }), Array.map(Struct.get('address')))),
                Match.orElse(() => Effect.succeed(Array.empty<NetAddress.IpAddress>())),
                Effect.mapError(blocked(url.href, 'DNS resolution failed')),
            );
            return addresses.some((address) => this.isBlockedAddress(address)) ? yield* blocked(url.href, 'resolved to blocked IP address')() : url;
        });
    }

    asSchema() {
        return Schema.URLFromString.check(Schema.makeFilter((url) => Result.match(this.checkUrl(url), { onSuccess: Function.constUndefined, onFailure: Struct.get('message') })));
    }

    #inspect(input: string | URL) {
        return Result.gen(this, function* () {
            const url = yield* Predicate.isString(input) ? Result.fromNullishOr(URL.parse(input), () => blocked(input, 'invalid URL')()) : Result.succeed(input);
            const reject = (condition: boolean, detail: string): Result.Result<void, WebhookError> => (condition ? Result.fail(blocked(url.href, detail)()) : Result.void);
            const port = String.isNonEmpty(url.port) ? Number(url.port) : defaultPorts[url.protocol];
            yield* reject(!this.protocols.includes(url.protocol), `disallowed protocol ${url.protocol}`);
            yield* reject(String.isNonEmpty(url.username) || String.isNonEmpty(url.password), 'disallowed credentials');
            yield* reject(this.ports === undefined ? port === 0 : port === undefined || !this.ports.includes(port), 'disallowed port');
            const host = yield* Result.mapError(parseHost(url.hostname), () => blocked(url.href, 'invalid hostname')());
            const canonical = canonicalHost(host);
            const scoped = NetAddress.isScopedIpv6Literal(host);
            yield* reject(scoped && !this.allowPrivate, 'disallowed scoped IPv6 address');
            yield* reject(this.allowedHosts !== undefined && !this.allowedHosts.some((pattern) => (pattern.startsWith('.') && canonical.endsWith(pattern)) || canonical === pattern || (scoped && host === pattern)), 'disallowed host');
            const inspected: Result.Result<{ readonly url: URL; readonly port: number | undefined; readonly domain: Host.DomainName | undefined }, WebhookError> = Host.isDomainName(host)
                ? reject(!this.allowPrivate && privateHosts.some((name) => canonical === name || canonical.endsWith(`.${name}`)), 'private hostname').pipe(Result.map(() => ({ url, port, domain: host })))
                : reject(this.isBlockedAddress(hostIp(host)), 'blocked IP address').pipe(Result.map(() => ({ url, port, domain: undefined })));
            return yield* inspected;
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const blocked = (url: string, detail: string) => WebhookError.of({ _tag: 'BlockedDestination', url, detail }, 'destination');

const hostIp = (host: Exclude<Host.Host, Host.DomainName>): NetAddress.IpAddress => (NetAddress.isIpAddress(host) ? host : NetAddress.ipFromStringUnsafe(host.slice(0, host.indexOf('%'))));

const canonicalHost = (host: Host.Host): string => (Host.isDomainName(host) ? Host.toRelative(host) : NetAddress.formatIp(NetAddress.toCanonical(hostIp(host))));

const parseHost = (raw: string) => (raw.startsWith('[') ? Result.map(Host.hostPortFromString(`${raw}:0`), Struct.get('host')) : Host.hostFromString(raw)).pipe(Result.filterOrFail((host) => host !== '.', Function.constVoid));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Destination };
