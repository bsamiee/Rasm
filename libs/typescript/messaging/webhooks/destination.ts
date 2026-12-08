import { Array, Data, Effect, Function, Match, Option, type Record, Result, Schema, String, Struct } from 'effect';
import { AddressResolver, Dns, Host, IpNetwork, NetAddress } from 'effect/net';
import { WebhookError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ipv6GlobalUnicast = IpNetwork.fromStringUnsafe('2000::/3');
const reservedIpv4 = Array.map(['0.0.0.0/8', '100.64.0.0/10', '192.0.0.0/24', '192.0.2.0/24', '192.88.99.0/24', '198.18.0.0/15', '198.51.100.0/24', '203.0.113.0/24', '240.0.0.0/4'], IpNetwork.fromStringUnsafe);
const reservedIpv6 = Array.map(['2001::/23', '2001:db8::/32', '2002::/16', '3fff::/20'], IpNetwork.fromStringUnsafe);
const defaultPorts: Record.ReadonlyRecord<string, number> = { 'http:': 80, 'https:': 443, 'ws:': 80, 'wss:': 443 };

// --- [MODELS] --------------------------------------------------------------------------

class Destination extends Data.Class<{
    readonly protocols: readonly string[];
    readonly allowPrivate: boolean;
    readonly ports: readonly number[] | undefined;
    readonly allowedHosts: readonly string[] | undefined;
    readonly blockedNetworks: readonly IpNetwork.IpNetwork[];
}> {
    // --- [CONSTRUCTORS]

    static make({ protocols = ['https:'], allowPrivate = false, ports, allowedHosts, blockedNetworks = [] }: { readonly [K in 'protocols' | 'allowPrivate' | 'ports' | 'allowedHosts']?: Destination[K] | undefined } & { readonly blockedNetworks?: readonly IpNetwork.IpNetworkInput[] | undefined } = {}) {
        return new Destination({
            protocols: Array.map(protocols, (protocol) => String.toLowerCase(String.trim(protocol)).replace(/:?$/u, ':')),
            allowPrivate,
            ports,
            allowedHosts: allowedHosts?.flatMap((entry) => {
                const pattern = String.trim(entry);
                return parseHost(pattern.replace(/^\./u, '')).pipe(
                    Result.filterOrFail((host) => !pattern.startsWith('.') || Host.isDomainName(host), Function.constVoid),
                    Result.map((host) => (NetAddress.isScopedIpv6Literal(host) ? host : `${pattern.startsWith('.') ? '.' : ''}${canonicalHost(host)}`)),
                    Result.getSuccess,
                    Option.toArray,
                );
            }),
            blockedNetworks: Array.map(blockedNetworks, IpNetwork.fromInputUnsafe),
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
            const services = { dns: Option.getOrUndefined(yield* Effect.serviceOption(Dns.Dns)), resolver: Option.getOrUndefined(yield* Effect.serviceOption(AddressResolver.AddressResolver)) };
            const addresses = yield* domain.pipe(
                Option.filter(() => !this.allowPrivate || Array.isReadonlyArrayNonEmpty(this.blockedNetworks)),
                Option.match({
                    onNone: () => Effect.succeed(Array.empty<NetAddress.IpAddress>()),
                    onSome: (host) =>
                        Match.value(services).pipe(
                            Match.when({ dns: Match.defined }, ({ dns }) => dns.lookup(host)),
                            Match.when({ resolver: Match.defined }, ({ resolver }) => Effect.map(resolver.resolve({ host, port: port ?? 443 }), Array.map(Struct.get('address')))),
                            Match.orElse(() => Effect.succeed(Array.empty<NetAddress.IpAddress>())),
                            Effect.mapError(blocked(url.href, 'DNS resolution failed')),
                        ),
                }),
            );
            yield* Effect.when(blocked(url.href, 'resolved to blocked IP address')(), Effect.succeed(addresses.some((address) => this.isBlockedAddress(address))));
            return url;
        }).pipe(Effect.withSpan('Webhook.destination'));
    }

    asSchema() {
        return Schema.URLFromString.check(Schema.makeFilter((url) => Result.match(this.checkUrl(url), { onSuccess: Function.constUndefined, onFailure: Struct.get('message') })));
    }

    #inspect(input: string | URL) {
        return Result.gen(this, function* () {
            const url = yield* Result.fromNullishOr(URL.parse(input), () => blocked(input.toString(), 'invalid URL')());
            const refuse = (checks: readonly (readonly [boolean, string])[]) =>
                Array.findFirst(checks, ([refused]) => refused).pipe(
                    Option.match({
                        onNone: () => Result.void,
                        onSome: ([, detail]) => Result.fail(blocked(url.href, detail)()),
                    }),
                );
            const port = String.isNonEmpty(url.port) ? Number(url.port) : defaultPorts[url.protocol];
            yield* refuse([
                [!this.protocols.includes(url.protocol), `disallowed protocol ${url.protocol}`],
                [String.isNonEmpty(url.username) || String.isNonEmpty(url.password), 'disallowed credentials'],
                [!(this.ports?.some((allowed) => allowed === port) ?? port !== 0), 'disallowed port'],
            ]);
            const host = yield* Result.mapError(parseHost(url.hostname), () => blocked(url.href, 'invalid hostname')());
            const canonical = canonicalHost(host);
            const scoped = NetAddress.isScopedIpv6Literal(host);
            yield* refuse([
                [scoped && !this.allowPrivate, 'disallowed scoped IPv6 address'],
                [this.allowedHosts?.some((pattern) => (pattern.startsWith('.') && canonical.endsWith(pattern)) || canonical === pattern || (scoped && host === pattern)) === false, 'disallowed host'],
                [Host.isDomainName(host) && !this.allowPrivate && ['localhost', 'local', 'internal'].some((name) => canonical === name || canonical.endsWith(`.${name}`)), 'private hostname'],
                [!Host.isDomainName(host) && this.isBlockedAddress(hostIp(host)), 'blocked IP address'],
            ]);
            return { url, port, domain: Option.liftPredicate(host, Host.isDomainName) };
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
