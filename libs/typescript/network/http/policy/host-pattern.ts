import { Data, Function, Match, type Record, Result, Schema, String } from 'effect';
import { Host, NetAddress } from 'effect/net';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULT_PORTS: Record.ReadonlyRecord<string, number | undefined> = { 'http:': 80, 'https:': 443, 'ws:': 80, 'wss:': 443 };
const bracketedAddress = /^\[(?<address>.+)\]$/v;

// --- [TYPES] ---------------------------------------------------------------------------

class HostPattern extends Data.Class<{ readonly host: string; readonly port?: number | undefined; readonly subdomains: boolean }> {
    static readonly Text = Schema.String.check(Schema.makeFilter((text) => Result.isSuccess(HostPattern.parse(text)), { expected: 'host, or a domain after a dot for its subdomains, followed by a port to match that port alone' }));

    static readonly parse = (text: string): Result.Result<HostPattern, unknown> => {
        const subdomains = text.startsWith('.');
        const authority = subdomains ? text.slice(1) : text;
        return Host.hostPortFromString(authority).pipe(
            Result.orElse(() => Result.map(Host.hostFromString(authority.replace(bracketedAddress, '$<address>')), (host) => ({ host, port: undefined }))),
            Result.filterOrFail(({ host }) => host !== '.' && (Host.isDomainName(host) || !subdomains), Function.constVoid),
            Result.map(({ host, port }) => new HostPattern({ host: HostPattern.canonical(host), port, subdomains })),
        );
    };

    static readonly locate = (url: URL): Result.Result<Host.HostPort, NetAddress.NetAddressError> => Host.hostPortFromString(`${url.hostname}:${String.isNonEmpty(url.port) ? url.port : DEFAULT_PORTS[url.protocol]}`);

    static readonly canonical = (host: Host.Host): string =>
        Host.formatHost(
            Match.value(host).pipe(
                Match.when(Host.isDomainName, Host.toRelative),
                Match.when(NetAddress.isIpAddress, (address) => NetAddress.toCanonical(address)),
                Match.orElse(Function.identity<Host.Host>),
            ),
        );

    matches({ host, port }: Host.HostPort): boolean {
        const name = HostPattern.canonical(host);
        return (this.subdomains ? name.endsWith(`.${this.host}`) : name === this.host) && port === (this.port ?? port);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostPattern };
