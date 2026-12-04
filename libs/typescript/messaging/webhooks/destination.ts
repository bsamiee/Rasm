import { Array, Data, Effect, Function, Option, Result, Schema, String, Struct } from 'effect';
import { AddressResolver, Dns, Host, IpNetwork, NetAddress } from 'effect/net';
import { WebhookError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ipv6GlobalUnicast = IpNetwork.fromStringUnsafe('2000::/3');
const reservedNetworks = Array.map(['0.0.0.0/8', '100.64.0.0/10', '192.0.0.0/24', '192.0.2.0/24', '192.88.99.0/24', '198.18.0.0/15', '198.51.100.0/24', '203.0.113.0/24', '240.0.0.0/4', '2001::/23', '2001:db8::/32', '2002::/16', '3fff::/20'], IpNetwork.fromStringUnsafe);
const defaultPorts: Readonly<Record<string, number>> = { 'http:': 80, 'https:': 443 };
const privateHostSuffixes = ['.localhost', '.local', '.internal'] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Destination extends Data.Class<{
    readonly protocols: readonly string[];
    readonly allowPrivate: boolean;
    readonly ports: readonly number[] | undefined;
    readonly allowedHosts: readonly string[] | undefined;
    readonly blockedNetworks: readonly IpNetwork.IpNetwork[];
}> {
    static readonly make = (
        options: {
            readonly protocols?: readonly string[];
            readonly allowPrivate?: boolean;
            readonly ports?: readonly number[];
            readonly allowedHosts?: readonly string[];
            readonly blockedNetworks?: readonly IpNetwork.IpNetwork[];
        } = {},
    ) =>
        new Destination({
            protocols: Array.map(options.protocols ?? ['https:'], normalizeProtocol),
            allowPrivate: options.allowPrivate ?? false,
            ports: options.ports,
            allowedHosts: options.allowedHosts === undefined ? undefined : Array.filterMap(options.allowedHosts, normalizeAllowedHost),
            blockedNetworks: options.blockedNetworks ?? [],
        });
    static readonly publicOnly = new Destination({
        protocols: ['https:'],
        allowPrivate: false,
        ports: undefined,
        allowedHosts: undefined,
        blockedNetworks: [],
    });
    static readonly permissive = new Destination({
        protocols: ['https:', 'http:'],
        allowPrivate: true,
        ports: undefined,
        allowedHosts: undefined,
        blockedNetworks: [],
    });

    isBlockedAddress(address: NetAddress.IpAddress): boolean {
        const canonical = NetAddress.toCanonical(address);
        if (this.blockedNetworks.some((network) => IpNetwork.contains(network, canonical) || (canonical !== address && IpNetwork.contains(network, address)))) {
            return true;
        }
        return !this.allowPrivate && isNonGlobalAddress(canonical);
    }

    checkUrl(input: string | URL): Result.Result<URL, WebhookError> {
        const raw = typeof input === 'string' ? input : input.href;
        const parsed = typeof input === 'string' ? URL.parse(input) : input;
        if (parsed === null) {
            return block(raw, 'invalid URL');
        }
        if (!this.protocols.includes(parsed.protocol)) {
            return block(parsed.href, `disallowed protocol ${parsed.protocol}`);
        }
        if (String.isNonEmpty(parsed.username) || String.isNonEmpty(parsed.password)) {
            return block(parsed.href, 'credentials not allowed');
        }
        const port = effectivePort(parsed);
        if (this.ports === undefined ? port === 0 : port === undefined || !this.ports.includes(port)) {
            return block(parsed.href, 'disallowed port');
        }
        return checkHost(this, parsed);
    }

    resolve(input: string | URL): Effect.Effect<URL, WebhookError> {
        return resolveDestination(this, input);
    }

    asSchema() {
        return Schema.URLFromString.check(
            Schema.makeFilter((url) =>
                Result.match(this.checkUrl(url), {
                    onSuccess: Function.constUndefined,
                    onFailure: ({ message }) => message,
                }),
            ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const block = (url: string, detail: string) => Result.fail(WebhookError.of({ _tag: 'BlockedDestination', url, detail }, 'destination')());

const normalizeProtocol = (protocol: string) => {
    const lower = String.toLowerCase(protocol);
    return lower.endsWith(':') ? lower : `${lower}:`;
};

const unbracketHost = (hostname: string) => (hostname.startsWith('[') && hostname.endsWith(']') ? hostname.slice(1, -1) : hostname);

const normalizeAllowedHost = (entry: string): Result.Result<string, void> => {
    const bare = unbracketHost(String.trim(entry));
    const ip = NetAddress.ipFromString(bare);
    if (Result.isSuccess(ip)) {
        return Result.succeed(NetAddress.formatIp(NetAddress.toCanonical(ip.success)));
    }
    const suffix = bare.startsWith('.');
    const candidate = suffix ? bare.slice(1) : bare;
    return Result.flatMap(Result.mapError(Host.domainNameFromString(candidate), Function.constVoid), (domain) => (domain === '.' ? Result.failVoid : Result.succeed(suffix ? `.${Host.toRelative(domain)}` : Host.toRelative(domain))));
};

const effectivePort = (url: URL) => (String.isNonEmpty(url.port) ? Number(url.port) : defaultPorts[url.protocol]);

const isPrivateHostname = (host: string) => host === 'localhost' || privateHostSuffixes.some((suffix) => host.endsWith(suffix));

const matchesAllowedDomain = (host: string, allowed: readonly string[]) => allowed.some((pattern) => (pattern.startsWith('.') ? host.endsWith(pattern) && host.length > pattern.length : host === pattern));

const checkIp = (destination: Destination, url: URL, address: NetAddress.IpAddress): Result.Result<URL, WebhookError> => {
    if (destination.allowedHosts !== undefined && !destination.allowedHosts.includes(NetAddress.formatIp(NetAddress.toCanonical(address)))) {
        return block(url.href, 'host not allowed');
    }
    return destination.isBlockedAddress(address) ? block(url.href, 'blocked IP address') : Result.succeed(url);
};

const checkHost = (destination: Destination, url: URL): Result.Result<URL, WebhookError> => {
    const bare = unbracketHost(url.hostname);
    if (bare.includes('%')) {
        if (Result.isFailure(NetAddress.scopedIpv6LiteralFromString(bare))) {
            return block(url.href, 'invalid hostname');
        }
        if (!destination.allowPrivate) {
            return block(url.href, 'scoped IPv6 address not allowed');
        }
        return Result.flatMap(Result.mapError(NetAddress.ipv6FromString(bare.slice(0, bare.indexOf('%'))), WebhookError.of({ _tag: 'BlockedDestination', url: url.href, detail: 'invalid hostname' }, 'destination')), (address) => checkIp(destination, url, address));
    }
    const ip = NetAddress.ipFromString(bare);
    if (Result.isSuccess(ip)) {
        return checkIp(destination, url, ip.success);
    }
    const domain = Host.domainNameFromString(bare);
    if (Result.isFailure(domain) || domain.success === '.') {
        return block(url.href, 'invalid hostname');
    }
    const normalized = Host.toRelative(domain.success);
    if (destination.allowedHosts !== undefined && !matchesAllowedDomain(normalized, destination.allowedHosts)) {
        return block(url.href, 'host not allowed');
    }
    if (!destination.allowPrivate && isPrivateHostname(normalized)) {
        return block(url.href, 'private hostname');
    }
    return Result.succeed(url);
};

const isNonGlobalAddress = (address: NetAddress.IpAddress) =>
    NetAddress.match(address, {
        onIpv4: (v4) => NetAddress.isLoopback(v4) || NetAddress.isUnspecified(v4) || NetAddress.isLinkLocal(v4) || NetAddress.isMulticast(v4) || NetAddress.isPrivate(v4) || NetAddress.isBroadcast(v4) || reservedNetworks.some((network) => IpNetwork.contains(network, v4)),
        onIpv6: (v6) => !IpNetwork.contains(ipv6GlobalUnicast, v6) || reservedNetworks.some((network) => IpNetwork.contains(network, v6)),
    });

const hasBlockedAddress = (destination: Destination) => (addresses: readonly NetAddress.IpAddress[]) => addresses.some((address) => destination.isBlockedAddress(address));

const resolveHostPort = (service: AddressResolver.AddressResolver['Service'], url: URL, domain: Host.DomainName, failDns: (cause?: unknown) => WebhookError) =>
    Effect.fromResult(Host.hostPort(domain, effectivePort(url) ?? 443)).pipe(
        Effect.flatMap((target) => service.resolve(target)),
        Effect.mapBoth({
            onSuccess: (entries) => Option.some<readonly NetAddress.IpAddress[]>(Array.map(entries, Struct.get('address'))),
            onFailure: failDns,
        }),
    );

const resolveViaAddressResolver = (url: URL, domain: Host.DomainName, failDns: (cause?: unknown) => WebhookError): Effect.Effect<Option.Option<readonly NetAddress.IpAddress[]>, WebhookError> =>
    Effect.flatMap(Effect.serviceOption(AddressResolver.AddressResolver), (resolver) =>
        Option.match(resolver, {
            onNone: () => Effect.succeedNone,
            onSome: (service) => resolveHostPort(service, url, domain, failDns),
        }),
    );

const lookupAddresses = (url: URL, domain: Host.DomainName): Effect.Effect<Option.Option<readonly NetAddress.IpAddress[]>, WebhookError> => {
    const failDns = WebhookError.of({ _tag: 'BlockedDestination', url: url.href, detail: 'DNS resolution failed' }, 'destination');
    return Effect.flatMap(Effect.serviceOption(Dns.Dns), (dns) =>
        Option.match(dns, {
            onSome: (service) => service.lookup(domain).pipe(Effect.mapBoth({ onSuccess: Option.some, onFailure: failDns })),
            onNone: () => resolveViaAddressResolver(url, domain, failDns),
        }),
    );
};

const resolveDestination = Effect.fn('Webhook.destination')(function* (destination: Destination, input: string | URL): Effect.fn.Return<URL, WebhookError> {
    const url = yield* Effect.fromResult(destination.checkUrl(input));
    if (destination.allowPrivate && destination.blockedNetworks.length === 0) {
        return url;
    }
    const host = unbracketHost(url.hostname);
    if (Result.isSuccess(NetAddress.ipFromString(host)) || Result.isSuccess(NetAddress.scopedIpv6LiteralFromString(host))) {
        return url;
    }
    const domain = yield* Effect.fromResult(Host.domainNameFromString(host)).pipe(Effect.mapError(WebhookError.of({ _tag: 'BlockedDestination', url: url.href, detail: 'invalid hostname' }, 'destination')));
    const addresses = yield* lookupAddresses(url, domain);
    return Option.exists(addresses, hasBlockedAddress(destination)) ? yield* Effect.fromResult(block(url.href, 'resolved to blocked IP address')) : url;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Destination };
