import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertNone } from '@effect/vitest/utils';
import { HttpError } from '@rasm/http/errors';
import { Egress } from '@rasm/http/policy/egress';
import { Config, ConfigProvider, Effect, Layer, Result, Schema } from 'effect';
import { HttpClient, HttpClientResponse, HttpRouter, HttpServerResponse } from 'effect/http';
import { IpNetwork } from 'effect/net';

// --- [FIXTURES] ------------------------------------------------------------------------

const RESTRICTED = Egress.make({ protocols: ['https:', 'wss:'], ports: [443, 8443], hosts: ['.bücher.example', 'exact.example', '93.184.216.34', '[2606:2800:220:1:248:1893:25C8:1946]'], blockedNetworks: [IpNetwork.fromStringUnsafe('93.184.216.0/24')] });

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { target: 'a plain HTTP URL', url: 'http://hooks.example.com/in', reason: { _tag: 'Protocol', protocol: 'http:' } },
    { target: 'a username and password', url: 'https://user:pass@hooks.example.com/in', reason: { _tag: 'Credentials' } },
    { target: 'a username alone', url: 'https://user@hooks.example.com/in', reason: { _tag: 'Credentials' } },
    { target: 'port zero', url: 'https://hooks.example.com:0/in', reason: { _tag: 'Port', port: 0 } },
    { target: 'the root domain', url: 'https://./', reason: { _tag: 'Host', host: '.' } },
    { target: 'localhost with a trailing dot', url: 'https://localhost./hook', reason: { _tag: 'Host', host: 'localhost' } },
    { target: 'a subdomain of localhost', url: 'https://api.localhost/hook', reason: { _tag: 'Host', host: 'api.localhost' } },
    { target: 'a subdomain of local', url: 'https://printer.local/hook', reason: { _tag: 'Host', host: 'printer.local' } },
    { target: 'a subdomain of internal', url: 'https://api.internal/hook', reason: { _tag: 'Host', host: 'api.internal' } },
    { target: 'link-local IPv4', url: 'https://169.254.169.254/latest/meta-data', reason: { _tag: 'Address', address: '169.254.169.254' } },
    { target: 'loopback IPv4 written as one integer', url: 'https://2130706433/hook', reason: { _tag: 'Address', address: '127.0.0.1' } },
    { target: 'loopback mapped into IPv6', url: 'https://[::ffff:127.0.0.1]/hook', reason: { _tag: 'Address', address: '127.0.0.1' } },
    { target: 'documentation IPv6', url: 'https://[2001:db8::1]/hook', reason: { _tag: 'Address', address: '2001:db8::1' } },
    { target: 'loopback under the NAT64 prefix', url: 'https://[64:ff9b::127.0.0.1]/hook', reason: { _tag: 'Address', address: '64:ff9b::7f00:1' } },
    { target: 'loopback in the IPv4-compatible range', url: 'https://[::127.0.0.1]/hook', reason: { _tag: 'Address', address: '::7f00:1' } },
] as const)('publicOnly refuses $target', ({ url, reason }) => {
    assert.deepStrictEqual(Egress.publicOnly.check(new URL(url)).pipe(Result.flip, Result.getOrThrow).reason, reason);
    assert.isTrue(Result.isFailure(Schema.decodeResult(Egress.publicOnly.schema())(url)));
});

it.each(['https://hooks.example.com/in', 'https://hooks.example.com./in', 'https://notlocalhost/in', 'https://93.184.216.34/in', 'https://[2606:2800:220:1:248:1893:25c8:1946]/in'])('publicOnly admits %s', (url) => {
    assert.strictEqual(Result.getOrThrow(Egress.publicOnly.check(new URL(url))).href, url);
    assert.strictEqual(Schema.decodeSync(Egress.publicOnly.schema())(url).href, url);
});

it.each(['https://hooks.bücher.example/in', 'wss://hooks.bücher.example:8443/ws', 'https://exact.example./in', 'https://[2606:2800:220:1:248:1893:25c8:1946]/in'])('admits %s under listed protocols, ports, and hosts', (url) => {
    assert.strictEqual(Result.getOrThrow(RESTRICTED.check(new URL(url))).href, new URL(url).href);
});

it.each([
    { url: 'https://bücher.example/in', reason: { _tag: 'Host', host: 'xn--bcher-kva.example' } },
    { url: 'https://sub.exact.example/in', reason: { _tag: 'Host', host: 'sub.exact.example' } },
    { url: 'https://exact.example:9443/in', reason: { _tag: 'Port', port: 9443 } },
    { url: 'ws://exact.example/in', reason: { _tag: 'Protocol', protocol: 'ws:' } },
    { url: 'https://93.184.216.34/in', reason: { _tag: 'Address', address: '93.184.216.34' } },
] as const)('refuses $url under listed protocols, ports, and hosts', ({ url, reason }) => {
    assert.deepStrictEqual(RESTRICTED.check(new URL(url)).pipe(Result.flip, Result.getOrThrow).reason, reason);
});

it.each(['.', '..', '.127.0.0.1', '', 'exact example'])('refuses host pattern %s', (pattern) => {
    assertNone(Egress.makeOption({ hosts: [pattern] }));
});

it.effect(
    'client refuses a redirect to a blocked address before connecting to it',
    Effect.fnUntraced(function* () {
        const http = HttpClient.make((request, { hostname }) => (hostname === 'hooks.example.com' ? Effect.succeed(HttpClientResponse.fromWeb(request, Response.redirect('https://127.0.0.1/secret'))) : Effect.die(hostname)));
        const refused = yield* Effect.flip(Egress.make({ redirects: 1 }).client(http).get('https://hooks.example.com/in'));
        assertInstanceOf(refused.reason.cause, HttpError);
        assert.deepStrictEqual(refused.reason.cause.reason, { _tag: 'Address', address: '127.0.0.1' });
    }),
);

it.effect(
    'client refuses a response that arrived from another URL',
    Effect.fnUntraced(function* () {
        const http = HttpClient.make((request) => Effect.succeed(HttpClientResponse.fromWeb(request, Object.defineProperty(new Response(), 'url', { value: 'https://evil.example/in' }))));
        const refused = yield* Effect.flip(Egress.publicOnly.client(http).get('https://hooks.example.com/in'));
        assertInstanceOf(refused.reason.cause, HttpError);
        assert.deepStrictEqual(refused.reason.cause.reason, { _tag: 'Redirect', location: 'https://evil.example/in' });
    }),
);

it.live.each([
    { redirects: 0, status: 302, location: '/second' },
    { redirects: 1, status: 302, location: '/last' },
    { redirects: 2, status: 204, location: undefined },
])(
    'layerConfig following $redirects redirects returns $status from a chain of two',
    Effect.fnUntraced(function* ({ redirects, status, location }) {
        const routes = Layer.mergeAll(HttpRouter.add('GET', '/first', HttpServerResponse.redirect('/second')), HttpRouter.add('GET', '/second', HttpServerResponse.redirect('/last')), HttpRouter.add('GET', '/last', HttpServerResponse.empty()));
        yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.build);
        const settings = ConfigProvider.fromUnknown({ egress: { protocols: ['http:'], hosts: ['127.0.0.1'], allowPrivate: 'true', redirects: `${redirects}` } });
        const response = yield* HttpClient.get('/first').pipe(Effect.provide(Egress.layerConfig(Config.schema(Egress, 'egress')).pipe(Layer.provide(ConfigProvider.layer(settings)))));
        assert.deepStrictEqual([response.status, response.headers['location']], [status, location]);
    }, Effect.provide(layerTest)),
);
