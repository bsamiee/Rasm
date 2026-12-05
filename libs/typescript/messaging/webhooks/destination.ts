import { Array, Context, Data, Effect, Function, Option, Predicate, Result, Schema, String, Struct } from 'effect';
import { Url } from 'effect/http';
import { AddressResolver, Dns, Host, IpNetwork, NetAddress } from 'effect/net';
import { WebhookError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ipv6GlobalUnicast = IpNetwork.fromStringUnsafe('2000::/3');
const reservedIpv4 = Array.map(['0.0.0.0/8', '100.64.0.0/10', '192.0.0.0/24', '192.0.2.0/24', '192.88.99.0/24', '198.18.0.0/15', '198.51.100.0/24', '203.0.113.0/24', '240.0.0.0/4'], IpNetwork.fromStringUnsafe);
const reservedIpv6 = Array.map(['2001::/23', '2001:db8::/32', '2002::/16', '3fff::/20'], IpNetwork.fromStringUnsafe);
const defaultPorts: Readonly<Record<string, number>> = { 'http:': 80, 'https:': 443, 'ws:': 80, 'wss:': 443 };
const privateHosts = ['localhost', 'local', 'internal'] as const;
const bracketedIpv6 = /^\[(?<address>[^[\]]*:[^[\]]*)\]$/u;

// --- [MODELS] --------------------------------------------------------------------------

class Destination extends Data.Class<{
    readonly protocols: readonly string[];
    readonly allowPrivate: boolean;
    readonly ports: readonly number[] | undefined;
    readonly allowedHosts: readonly string[] | undefined;
    readonly blockedNetworks: readonly IpNetwork.IpNetwork[];
}> {
    // --- [CONSTRUCTORS]

    static make(
        options: {
            readonly protocols?: readonly string[] | undefined;
            readonly allowPrivate?: boolean | undefined;
            readonly ports?: readonly number[] | undefined;
            readonly allowedHosts?: readonly string[] | undefined;
            readonly blockedNetworks?: readonly IpNetwork.IpNetworkInput[] | undefined;
        } = {},
    ) {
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
                              Result.filterOrFail((host) => !wildcard || host.domain !== undefined, Function.constVoid),
                              Result.map((host) => (wildcard ? `.${host.canonical}` : (host.scoped ?? host.canonical))),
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
            if (domain === undefined || (this.allowPrivate && this.blockedNetworks.length === 0)) {
                return url;
            }
            const context = yield* Effect.context<never>();
            const addresses = yield* Context.getOption(context, Dns.Dns).pipe(
                Option.map((service): Effect.Effect<readonly NetAddress.IpAddress[], Dns.DnsError | NetAddress.NetAddressError> => service.lookup(domain)),
                Option.orElse(() => Option.map(Context.getOption(context, AddressResolver.AddressResolver), (service) => Effect.map(service.resolve({ host: domain, port: port ?? 443 }), Array.map(Struct.get('address'))))),
                Effect.transposeOption,
                Effect.mapError(blocked(url.href, 'DNS resolution failed')),
            );
            return Option.getOrElse(addresses, Array.empty).some((address) => this.isBlockedAddress(address)) ? yield* blocked(url.href, 'resolved to blocked IP address')() : url;
        }).pipe(Effect.withSpan('Webhook.destination'));
    }

    asSchema() {
        return Schema.URLFromString.check(Schema.makeFilter((url) => Result.match(this.checkUrl(url), { onSuccess: Function.constUndefined, onFailure: Struct.get('message') })));
    }

    #inspect(input: string | URL): Result.Result<{ readonly url: URL; readonly port: number | undefined; readonly domain: Host.DomainName | undefined }, WebhookError> {
        return Result.gen(this, function* () {
            const url = yield* Predicate.isString(input) ? Result.mapError(Url.fromString(input), blocked(input, 'invalid URL')) : Result.succeed(input);
            const port = String.isNonEmpty(url.port) ? Number(url.port) : defaultPorts[url.protocol];
            const urlDenial = [
                this.protocols.includes(url.protocol) ? undefined : `disallowed protocol ${url.protocol}`,
                String.isNonEmpty(url.username) || String.isNonEmpty(url.password) ? 'credentials not allowed' : undefined,
                (this.ports === undefined && port === 0) || (this.ports !== undefined && (port === undefined || !this.ports.includes(port))) ? 'disallowed port' : undefined,
            ].find(Predicate.isNotUndefined);
            if (urlDenial !== undefined) {
                return yield* Result.fail(blocked(url.href, urlDenial)());
            }
            const host = yield* Result.mapError(parseHost(url.hostname), () => blocked(url.href, 'invalid hostname')());
            const hostDenial = [
                host.scoped !== undefined && !this.allowPrivate ? 'scoped IPv6 address not allowed' : undefined,
                this.allowedHosts !== undefined && !this.allowedHosts.some((pattern) => (pattern.startsWith('.') && host.canonical.endsWith(pattern)) || host.canonical === pattern || host.scoped === pattern) ? 'host not allowed' : undefined,
                host.address === undefined && !this.allowPrivate && privateHosts.some((name) => host.canonical === name || host.canonical.endsWith(`.${name}`)) ? 'private hostname' : undefined,
                host.address !== undefined && this.isBlockedAddress(host.address) ? 'blocked IP address' : undefined,
            ].find(Predicate.isNotUndefined);
            return hostDenial === undefined ? { url, port, domain: host.domain } : yield* Result.fail(blocked(url.href, hostDenial)());
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const blocked = (url: string, detail: string) => WebhookError.of({ _tag: 'BlockedDestination', url, detail }, 'destination');

const parseHost = (raw: string) =>
    Host.hostFromString(raw.replace(bracketedIpv6, '$<address>')).pipe(
        Result.filterOrFail((host) => host !== '.', Function.constVoid),
        Result.mapBoth({
            onSuccess: (host) => {
                if (Host.isDomainName(host)) {
                    return { domain: host, address: undefined, canonical: Host.toRelative(host), scoped: undefined };
                }
                const address = NetAddress.isIpAddress(host) ? host : NetAddress.ipFromStringUnsafe(host.slice(0, host.indexOf('%')));
                return { domain: undefined, address, canonical: NetAddress.formatIp(NetAddress.toCanonical(address)), scoped: NetAddress.isIpAddress(host) ? undefined : host };
            },
            onFailure: Function.constVoid,
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Destination };
