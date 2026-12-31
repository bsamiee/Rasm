import { Array, Data, Function, type Record, Result, Schema, String } from 'effect';
import { Host, NetAddress } from 'effect/net';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULT_PORTS: Record.ReadonlyRecord<string, number | undefined> = { 'http:': 80, 'https:': 443, 'ws:': 80, 'wss:': 443 };

const bracketedAddress = /^\[(?<address>.+)\]$/v;

// --- [TYPES] ---------------------------------------------------------------------------

class HostPattern extends Data.Class<{ readonly host: string; readonly port?: number | undefined; readonly subdomains: boolean }> {
    static readonly Hosts = Schema.String.check(Schema.makeFilter((text) => Result.isSuccess(HostPattern.#parse(text)), { expected: 'host, or a domain after a dot for its subdomains, followed by a port to match that port alone' })).pipe(Schema.Array, Schema.optionalKey);

    static readonly locate = (url: URL) =>
        Host.hostPortFromString(`${url.hostname}:${String.isNonEmpty(url.port) ? url.port : DEFAULT_PORTS[url.protocol]}`).pipe(
            Result.filterOrFail(({ host }) => host !== '.', Function.constVoid),
            Result.map(({ host, port }) => ({ host, port, name: HostPattern.#canonical(host) })),
        );

    static readonly compile = (hosts: readonly string[]) => {
        const patterns = Array.filterMap(hosts, HostPattern.#parse);
        return ({ name, port }: Result.Result.Success<ReturnType<typeof HostPattern.locate>>) => patterns.some((pattern) => pattern.#matches(name, port));
    };

    static readonly #parse = (text: string): Result.Result<HostPattern, unknown> => {
        const subdomains = text.startsWith('.');
        const authority = subdomains ? text.slice(1) : text;
        return Host.hostPortFromString(authority).pipe(
            Result.orElse(() => Result.map(Host.hostFromString(authority.replace(bracketedAddress, '$<address>')), (host) => ({ host, port: undefined }))),
            Result.filterOrFail(({ host }) => host !== '.' && (Host.isDomainName(host) || !subdomains), Function.constVoid),
            Result.map(({ host, port }) => new HostPattern({ host: HostPattern.#canonical(host), port, subdomains })),
        );
    };

    static readonly #canonical = (host: Host.Host): string => {
        const relative = Host.isDomainName(host) ? Host.toRelative(host) : host;
        return Host.formatHost(NetAddress.isIpAddress(relative) ? NetAddress.toCanonical(relative) : relative);
    };

    #matches(name: string, port: number): boolean {
        return port === (this.port ?? port) && (this.subdomains ? name.endsWith(`.${this.host}`) : name === this.host);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostPattern };
