import { assert, it } from '@effect/vitest';
import { HttpSecurityError } from '@rasm/http/errors';
import { Egress } from '@rasm/http/policy/egress';
import { Effect, Option, Result, Schema } from 'effect';
import { FetchHttpClient, HttpClient } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PUBLIC_ONLY_REFUSALS = [
    { label: 'http protocol', url: 'http://hooks.example.com/in', reason: 'Protocol' },
    { label: 'username and password', url: 'https://user:pass@hooks.example.com/in', reason: 'Credentials' },
    { label: 'username only', url: 'https://user@hooks.example.com/in', reason: 'Credentials' },
    { label: 'port zero', url: 'https://hooks.example.com:0/in', reason: 'Port' },
    { label: 'bare dot host', url: 'https://./', reason: 'Host' },
    { label: 'localhost', url: 'https://localhost/hook', reason: 'Host' },
    { label: 'trailing-dot localhost', url: 'https://localhost./hook', reason: 'Host' },
    { label: 'subdomain of localhost', url: 'https://api.localhost/hook', reason: 'Host' },
    { label: 'subdomain of local', url: 'https://printer.local/hook', reason: 'Host' },
    { label: 'subdomain of internal', url: 'https://api.internal/hook', reason: 'Host' },
    { label: 'IPv4 link-local metadata', url: 'https://169.254.169.254/latest/meta-data', reason: 'Address' },
    { label: 'IPv4-mapped loopback', url: 'https://[::ffff:127.0.0.1]/hook', reason: 'Address' },
    { label: 'deprecated IPv4-compat loopback', url: 'https://[::127.0.0.1]/hook', reason: 'Address' },
    { label: 'IPv6 documentation 2001:db8::/32', url: 'https://[2001:db8::1]/hook', reason: 'Address' },
    { label: 'IPv6 NAT64 well-known prefix', url: 'https://[64:ff9b::127.0.0.1]/hook', reason: 'Address' },
] as const;

const PUBLIC_ONLY_ADMITTED = ['https://hooks.example.com/in', 'https://hooks.example.com./in', 'https://93.184.216.34/in', 'https://[2606:2800:220:1:248:1893:25c8:1946]/in'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const refusalTag = (result: Result.Result<URL, HttpSecurityError>) => Result.match(result, { onSuccess: () => 'Admitted', onFailure: ({ reason }) => reason._tag });

const securityReason = (cause: unknown) =>
    Option.fromUndefinedOr(cause).pipe(
        Option.filter(Schema.is(HttpSecurityError)),
        Option.map(({ reason }) => reason._tag),
        Option.getOrUndefined,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each(PUBLIC_ONLY_REFUSALS)('publicOnly refuses $label with reason $reason', ({ url, reason }) => {
    assert.strictEqual(refusalTag(Egress.publicOnly.check(new URL(url))), reason);
    assert.isTrue(Result.isFailure(Schema.decodeResult(Egress.publicOnly.schema())(url)));
});

it.each(PUBLIC_ONLY_ADMITTED)('publicOnly admits %s', (url) => {
    assert.strictEqual(Result.getOrThrow(Egress.publicOnly.check(new URL(url))).href, url);
    assert.strictEqual(Result.getOrThrow(Schema.decodeResult(Egress.publicOnly.schema())(url)).href, url);
});

it('enforces leading-dot subdomain patterns, exact hosts, ports, protocols, and blockedNetworks', () => {
    const scoped = Result.getOrThrow(Schema.decodeResult(Egress)({ protocols: ['https:', 'wss:'], ports: [443, 8443], hosts: ['.bücher.example', 'exact.example', '93.184.216.34'], blockedNetworks: ['93.184.216.0/24'] }));

    assert.strictEqual(refusalTag(scoped.check(new URL('https://hooks.bücher.example/in'))), 'Admitted');
    assert.strictEqual(refusalTag(scoped.check(new URL('wss://hooks.bücher.example:8443/ws'))), 'Admitted');
    assert.strictEqual(refusalTag(scoped.check(new URL('https://bücher.example/in'))), 'Host');
    assert.strictEqual(refusalTag(scoped.check(new URL('https://exact.example/in'))), 'Admitted');
    assert.strictEqual(refusalTag(scoped.check(new URL('https://sub.exact.example/in'))), 'Host');
    assert.strictEqual(refusalTag(scoped.check(new URL('https://exact.example:9443/in'))), 'Port');
    assert.strictEqual(refusalTag(scoped.check(new URL('https://93.184.216.34/in'))), 'Address');
    assert.isTrue(Result.isFailure(Schema.decodeResult(Egress)({ hosts: ['.'] })));
    assert.isTrue(Result.isFailure(Schema.decodeResult(Egress)({ hosts: ['.127.0.0.1'] })));
});

it.effect(
    'client re-checks every redirect hop and refuses silent redirect rewrites',
    Effect.fnUntraced(function* () {
        const policy = Egress.make({ redirects: 2 });
        const blocked = yield* HttpClient.HttpClient.use((http) => policy.client(http).get('https://start.example/a')).pipe(
            Effect.provideService(FetchHttpClient.Fetch, (input) => {
                const { url } = new Request(input);
                return Promise.resolve(url === 'https://start.example/a' ? new Response(null, { status: 302, headers: { location: 'https://127.0.0.1/secret' } }) : new Response('ok', { status: 200 }));
            }),
            Effect.flip,
        );
        assert.strictEqual(blocked.reason._tag, 'InvalidUrlError');
        assert.strictEqual(securityReason(blocked.reason.cause), 'Address');

        const ok = yield* HttpClient.HttpClient.use((http) => policy.client(http).get('https://a.example/go')).pipe(
            Effect.provideService(FetchHttpClient.Fetch, (input) => {
                const { url } = new Request(input);
                return Promise.resolve(url === 'https://a.example/go' ? new Response(null, { status: 302, headers: { location: 'https://b.example/done' } }) : new Response('reached', { status: 200 }));
            }),
        );
        assert.strictEqual(ok.status, 200);
        assert.strictEqual(yield* ok.text, 'reached');

        const hijacked = yield* HttpClient.HttpClient.use((http) => Egress.publicOnly.client(http).get('https://a.example/go')).pipe(
            Effect.provideService(FetchHttpClient.Fetch, () => {
                const response = new Response('rewritten', { status: 200 });
                Object.defineProperty(response, 'url', { value: 'https://evil.example/hijacked' });
                return Promise.resolve(response);
            }),
            Effect.flip,
        );
        assert.strictEqual(hijacked.reason._tag, 'InvalidUrlError');
        assert.strictEqual(securityReason(hijacked.reason.cause), 'Redirect');
    }, Effect.provide(FetchHttpClient.layer)),
);
