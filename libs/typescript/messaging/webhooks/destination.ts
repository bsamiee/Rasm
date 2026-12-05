import { Array, Context, Data, Effect, Function, Option, Predicate, Result, Schema, String, Struct } from 'effect';
import { AddressResolver, Dns, Host, IpNetwork, NetAddress } from 'effect/net';
import { WebhookError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ipv6GlobalUnicast = IpNetwork.fromStringUnsafe('2000::/3');
const reservedIpv4 = Array.map(['0.0.0.0/8', '100.64.0.0/10', '192.0.0.0/24', '192.0.2.0/24', '192.88.99.0/24', '198.18.0.0/15', '198.51.100.0/24', '203.0.113.0/24', '240.0.0.0/4'], IpNetwork.fromStringUnsafe);
const reservedIpv6 = Array.map(['2001::/23', '2001:db8::/32', '2002::/16', '3fff::/20'], IpNetwork.fromStringUnsafe);
const defaultPorts: Readonly<Record<string, number>> = { 'http:': 80, 'https:': 443, 'ws:': 80, 'wss:': 443 };
const privateHostSuffixes = ['.localhost', '.local', '.internal'] as const;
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

    static readonly make = (
        options: {
            readonly protocols?: readonly string[] | undefined;
            readonly allowPrivate?: boolean | undefined;
            readonly ports?: readonly number[] | undefined;
            readonly allowedHosts?: readonly string[] | undefined;
            readonly blockedNetworks?: readonly IpNetwork.IpNetworkInput[] | undefined;
        } = {},
    ) =>
        new Destination({
            protocols: Array.map(options.protocols ?? ['https:'], (protocol) => {
                const lower = String.toLowerCase(protocol);
                return lower.endsWith(':') ? lower : `${lower}:`;
            }),
            allowPrivate: options.allowPrivate ?? false,
            ports: options.ports,
            allowedHosts:
                options.allowedHosts === undefined
                    ? undefined
                    : Array.filterMap(options.allowedHosts, (entry) => {
                          const hostText = String.trim(entry).replace(bracketedIpv6, '$<address>');
                          if (hostText.startsWith('.')) {
                              const parsed = Host.domainNameFromString(hostText.slice(1));
                              return Result.isFailure(parsed) || parsed.success === '.' ? Result.failVoid : Result.succeed(`.${Host.toRelative(parsed.success)}`);
                          }
                          const parsed = Host.hostFromString(hostText);
                          if (Result.isFailure(parsed) || parsed.success === '.') {
                              return Result.failVoid;
                          }
                          const host = parsed.success;
                          if (NetAddress.isIpAddress(host)) {
                              return Result.succeed(NetAddress.formatIp(NetAddress.toCanonical(host)));
                          }
                          return Result.succeed(NetAddress.isScopedIpv6Literal(host) ? host : Host.toRelative(host));
                      }),
            blockedNetworks: Array.map(options.blockedNetworks ?? [], IpNetwork.fromInputUnsafe),
        });

    static readonly publicOnly = Destination.make();

    static readonly permissive = Destination.make({ protocols: ['https:', 'http:'], allowPrivate: true });

    // --- [OPERATIONS]

    isBlockedAddress(address: NetAddress.IpAddress): boolean {
        const canonical = NetAddress.toCanonical(address);
        if (this.blockedNetworks.some((network) => IpNetwork.contains(network, canonical) || (canonical !== address && IpNetwork.contains(network, address)))) {
            return true;
        }
        return (
            !this.allowPrivate &&
            NetAddress.match(canonical, {
                onIpv4: (v4) => !NetAddress.isUnicast(v4) || NetAddress.isLoopback(v4) || NetAddress.isLinkLocal(v4) || NetAddress.isPrivate(v4) || reservedIpv4.some(IpNetwork.contains(v4)),
                onIpv6: (v6) => !IpNetwork.contains(ipv6GlobalUnicast, v6) || reservedIpv6.some(IpNetwork.contains(v6)),
            })
        );
    }

    checkUrl(input: string | URL): Result.Result<URL, WebhookError> {
        return Result.map(inspectUrl(this, input), Struct.get('url'));
    }

    resolve(input: string | URL): Effect.Effect<URL, WebhookError> {
        return Effect.gen({ self: this }, function* () {
            const { url, port, domain } = yield* Effect.fromResult(inspectUrl(this, input));
            if (domain === undefined || (this.allowPrivate && this.blockedNetworks.length === 0)) {
                return url;
            }
            const context = yield* Effect.context<never>();
            const lookup = Context.getOption(context, Dns.Dns).pipe(
                Option.map((service): Effect.Effect<readonly NetAddress.IpAddress[], Dns.DnsError | NetAddress.NetAddressError> => service.lookup(domain)),
                Option.orElse(() => Context.getOption(context, AddressResolver.AddressResolver).pipe(Option.map((service) => Effect.map(service.resolve({ host: domain, port: port ?? 443 }), Array.map(Struct.get('address')))))),
            );
            if (Option.isNone(lookup)) {
                return url;
            }
            const addresses = yield* Effect.mapError(lookup.value, WebhookError.of({ _tag: 'BlockedDestination', url: url.href, detail: 'DNS resolution failed' }, 'destination'));
            return addresses.some((address) => this.isBlockedAddress(address)) ? yield* WebhookError.of({ _tag: 'BlockedDestination', url: url.href, detail: 'resolved to blocked IP address' }, 'destination')() : url;
        }).pipe(Effect.withSpan('Webhook.destination'));
    }

    asSchema() {
        return Schema.URLFromString.check(
            Schema.makeFilter((url) =>
                Result.match(this.checkUrl(url), {
                    onSuccess: Function.constUndefined,
                    onFailure: Struct.get('message'),
                }),
            ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const inspectUrl = (destination: Destination, input: string | URL): Result.Result<{ readonly url: URL; readonly port: number | undefined; readonly domain: Host.DomainName | undefined }, WebhookError> => {
    const parsed = Predicate.isString(input) ? URL.parse(input) : input;
    if (parsed === null) {
        return Result.fail(WebhookError.of({ _tag: 'BlockedDestination', url: Predicate.isString(input) ? input : input.href, detail: 'invalid URL' }, 'destination')());
    }
    const fail = (detail: string) => Result.fail(WebhookError.of({ _tag: 'BlockedDestination', url: parsed.href, detail }, 'destination')());
    if (!destination.protocols.includes(parsed.protocol)) {
        return fail(`disallowed protocol ${parsed.protocol}`);
    }
    if (String.isNonEmpty(parsed.username) || String.isNonEmpty(parsed.password)) {
        return fail('credentials not allowed');
    }
    const port = String.isNonEmpty(parsed.port) ? Number(parsed.port) : defaultPorts[parsed.protocol];
    if (destination.ports === undefined ? port === 0 : port === undefined || !destination.ports.includes(port)) {
        return fail('disallowed port');
    }
    const host = Host.hostFromString(parsed.hostname.replace(bracketedIpv6, '$<address>'));
    if (Result.isFailure(host) || host.success === '.') {
        return fail('invalid hostname');
    }
    const value = host.success;
    if (Host.isDomainName(value)) {
        const domain = Host.toRelative(value);
        if (destination.allowedHosts !== undefined && !destination.allowedHosts.some((pattern) => (pattern.startsWith('.') ? domain.endsWith(pattern) && domain.length > pattern.length : domain === pattern))) {
            return fail('host not allowed');
        }
        if (!destination.allowPrivate && (domain === 'localhost' || privateHostSuffixes.some((suffix) => domain.endsWith(suffix)))) {
            return fail('private hostname');
        }
        return Result.succeed({ url: parsed, port, domain: value });
    }
    if (NetAddress.isScopedIpv6Literal(value) && !destination.allowPrivate) {
        return fail('scoped IPv6 address not allowed');
    }
    const address = NetAddress.isIpAddress(value) ? value : NetAddress.ipFromStringUnsafe(value.slice(0, value.indexOf('%')));
    const canonical = NetAddress.formatIp(NetAddress.toCanonical(address));
    if (destination.allowedHosts !== undefined && !destination.allowedHosts.includes(canonical) && (!NetAddress.isScopedIpv6Literal(value) || !destination.allowedHosts.includes(value))) {
        return fail('host not allowed');
    }
    return destination.isBlockedAddress(address) ? fail('blocked IP address') : Result.succeed({ url: parsed, port, domain: undefined });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Destination };
