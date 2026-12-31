import { createServer } from 'node:http';
import { layerServer, layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertNone } from '@effect/vitest/utils';
import { HttpError } from '@rasm/http/errors';
import { EgressPolicy } from '@rasm/http/policy/egress';
import { Array, Config, ConfigProvider, Context, Effect, flow, Layer, Option, Result, Schema, Struct } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse, HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { IpNetwork, NetAddress } from 'effect/net';

// --- [FIXTURES] ------------------------------------------------------------------------

const RESTRICTED = EgressPolicy.make({ protocols: ['https:', 'wss:'], ports: [443, 8443], hosts: ['.bücher.example', 'exact.example', '93.184.216.34', '[2606:2800:220:1:248:1893:25C8:1946]'], blockedNetworks: [IpNetwork.fromStringUnsafe('93.184.216.0/24')] });
const SITE = EgressPolicy.make({ allowedNetworks: [IpNetwork.fromStringUnsafe('10.4.0.0/16')], blockedNetworks: [IpNetwork.fromStringUnsafe('10.4.8.0/24')] });

// --- [TESTS] ---------------------------------------------------------------------------

// --- [URLS]

it.each([
    { target: 'a plain HTTP URL', url: 'http://hooks.example.com/in', reason: { _tag: 'DisallowedProtocol', protocol: 'http:' } },
    { target: 'a username and password', url: 'https://user:pass@hooks.example.com/in', reason: { _tag: 'DisallowedCredentials' } },
    { target: 'a username alone', url: 'https://user@hooks.example.com/in', reason: { _tag: 'DisallowedCredentials' } },
    { target: 'port zero', url: 'https://hooks.example.com:0/in', reason: { _tag: 'DisallowedPort', port: 0 } },
    { target: 'the root domain', url: 'https://./', reason: { _tag: 'DisallowedHost', host: '.' } },
    { target: 'localhost with a trailing dot', url: 'https://localhost./hook', reason: { _tag: 'DisallowedHost', host: 'localhost' } },
    { target: 'a subdomain of localhost', url: 'https://api.localhost/hook', reason: { _tag: 'DisallowedHost', host: 'api.localhost' } },
    { target: 'a subdomain of local', url: 'https://printer.local/hook', reason: { _tag: 'DisallowedHost', host: 'printer.local' } },
    { target: 'a subdomain of internal', url: 'https://api.internal/hook', reason: { _tag: 'DisallowedHost', host: 'api.internal' } },
    { target: 'the metadata address of a cloud', url: 'https://169.254.169.254/latest/meta-data', reason: { _tag: 'DisallowedAddress', address: '169.254.169.254', range: 'linkLocal' } },
    { target: 'loopback IPv4 written as one integer', url: 'https://2130706433/hook', reason: { _tag: 'DisallowedAddress', address: '127.0.0.1', range: 'loopback' } },
] as const)('publicOnly refuses $target', ({ url, reason }) => {
    const error = EgressPolicy.publicOnly.check(new URL(url)).pipe(Result.flip, Result.getOrThrow);
    assert.deepStrictEqual(error.reason, reason);
    assert.include(Schema.decodeResult(EgressPolicy.publicOnly.schema())(url).pipe(Result.flip, Result.getOrThrow).message, error.message);
});

it.each(['https://hooks.example.com/in', 'https://hooks.example.com./in', 'https://notlocalhost/in', 'https://93.184.216.34/in', 'https://[2606:2800:220:1:248:1893:25c8:1946]/in'])('publicOnly admits %s', (url) => {
    assert.strictEqual(Result.getOrThrow(EgressPolicy.publicOnly.check(new URL(url))).href, url);
    assert.strictEqual(Schema.decodeSync(EgressPolicy.publicOnly.schema())(url).href, url);
});

it.each(['https://hooks.bücher.example/in', 'wss://hooks.bücher.example:8443/ws', 'https://exact.example./in', 'https://[2606:2800:220:1:248:1893:25c8:1946]/in'])('admits %s under listed protocols, ports, and hosts', (url) => {
    assert.strictEqual(Result.getOrThrow(RESTRICTED.check(new URL(url))).href, new URL(url).href);
});

it.each([
    { url: 'https://bücher.example/in', reason: { _tag: 'DisallowedHost', host: 'xn--bcher-kva.example' } },
    { url: 'https://sub.exact.example/in', reason: { _tag: 'DisallowedHost', host: 'sub.exact.example' } },
    { url: 'https://exact.example:9443/in', reason: { _tag: 'DisallowedPort', port: 9443 } },
    { url: 'ws://exact.example/in', reason: { _tag: 'DisallowedProtocol', protocol: 'ws:' } },
    { url: 'https://93.184.216.34/in', reason: { _tag: 'DisallowedAddress', address: '93.184.216.34', range: '93.184.216.0/24' } },
] as const)('refuses $url under listed protocols, ports, and hosts', ({ url, reason }) => {
    assert.deepStrictEqual(RESTRICTED.check(new URL(url)).pipe(Result.flip, Result.getOrThrow).reason, reason);
});

it('admits a name of an internal network that a policy states, on the port it states', () => {
    const policy = EgressPolicy.make({ hosts: ['.internal', 'api.example:8443'] });
    const admitted = ['https://metrics.internal/', 'https://api.example:8443/', 'https://api.example/', 'https://printer.local/'].map((url) => Result.isSuccess(policy.check(new URL(url))));
    assert.deepStrictEqual(admitted, [true, true, false, false]);
});

// --- [ADDRESSES]

it.each(['9.255.255.255', '10.4.0.0', '10.4.7.255', '10.4.9.0', '10.4.255.255', '::ffff:10.4.0.1', '2606:2800:220:1:248:1893:25c8:1946'])('checkAddress admits %s, which is public or in the one allowed private network', (address) => {
    assert.deepStrictEqual(Result.getOrThrow(SITE.checkAddress(NetAddress.ipFromStringUnsafe(address))), NetAddress.ipFromStringUnsafe(address));
});

it.each([
    ['10.3.255.255', '10.3.255.255', 'private'],
    ['10.5.0.0', '10.5.0.0', 'private'],
    ['10.4.8.0', '10.4.8.0', '10.4.8.0/24'],
    ['10.4.8.255', '10.4.8.255', '10.4.8.0/24'],
    ['100.64.0.1', '100.64.0.1', 'carrierGradeNat'],
    ['::ffff:127.0.0.1', '127.0.0.1', 'loopback'],
    ['::7f00:1', '::7f00:1', 'reserved'],
    ['64:ff9b::7f00:1', '64:ff9b::7f00:1', 'rfc6052'],
    ['2001:db8::1', '2001:db8::1', 'reserved'],
    ['fd00::1', 'fd00::1', 'uniqueLocal'],
])('checkAddress refuses %s as %s, held by %s', (given, address, range) => {
    assert.deepStrictEqual(SITE.checkAddress(NetAddress.ipFromStringUnsafe(given)).pipe(Result.flip, Result.getOrThrow).reason, { _tag: 'DisallowedAddress', address, range });
});

// --- [CONSTRUCTION]

it('refuses a blocked network that leaves nothing of an allowed one, and takes one inside it', () => {
    const networks = (allowed: string, blocked: string) => EgressPolicy.makeOption({ allowedNetworks: [IpNetwork.fromStringUnsafe(allowed)], blockedNetworks: [IpNetwork.fromStringUnsafe(blocked)] });
    assert.deepStrictEqual([networks('10.4.0.0/16', '10.0.0.0/8'), networks('10.4.0.0/16', '10.4.0.0/16'), networks('10.4.0.0/16', '10.4.8.0/24')].map(Option.isSome), [false, false, true]);
});

it.each(['.', '..', '.127.0.0.1', '', 'exact example'])('refuses host pattern %s', (pattern) => {
    assertNone(EgressPolicy.makeOption({ hosts: [pattern] }));
});

// --- [CLIENT]

it.effect(
    'client refuses a redirect to a blocked address before connecting to it',
    Effect.fnUntraced(function* () {
        const http = HttpClient.make((request, { hostname }) => (hostname === 'hooks.example.com' ? Effect.succeed(HttpClientResponse.fromWeb(request, Response.redirect('https://127.0.0.1/secret'))) : Effect.die(hostname)));
        const error = yield* Effect.flip(EgressPolicy.make({ redirects: 1 }).client(http).get('https://hooks.example.com/in'));
        assertInstanceOf(error.reason.cause, HttpError);
        assert.deepStrictEqual(error.reason.cause.reason, { _tag: 'DisallowedAddress', address: '127.0.0.1', range: 'loopback' });
    }),
);

it.effect(
    'client refuses a response that arrived from another URL',
    Effect.fnUntraced(function* () {
        const http = HttpClient.make((request) => Effect.succeed(HttpClientResponse.fromWeb(request, Object.defineProperty(new Response(), 'url', { value: 'https://evil.example/in' }))));
        const error = yield* Effect.flip(EgressPolicy.publicOnly.client(http).get('https://hooks.example.com/in'));
        assertInstanceOf(error.reason.cause, HttpError);
        assert.deepStrictEqual(error.reason.cause.reason, { _tag: 'DisallowedRedirect', location: 'https://evil.example/in' });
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
        const response = yield* HttpClient.get('/first').pipe(Effect.provide(EgressPolicy.layerConfig(Config.schema(EgressPolicy, 'egress')).pipe(Layer.provide(ConfigProvider.layer(settings)))));
        assert.deepStrictEqual([response.status, response.headers['location']], [status, location]);
    }, Effect.provide(layerTest)),
);

it.live.each([
    { hops: 'within its origin', via: [], key: 'secret' },
    { hops: 'to another origin', via: ['other'], key: null },
    { hops: 'to another origin and back', via: ['other', 'own'], key: null },
] as const)(
    'client redirected $hops sends the key its caller set as $key, and Accept always',
    Effect.fnUntraced(
        function* ({ via, key }) {
            const routes = Layer.merge(
                HttpRouter.add(
                    'GET',
                    '/to',
                    Effect.map(HttpServerRequest.schemaSearchParams(Schema.Struct({ next: Schema.String })), ({ next }) => HttpServerResponse.redirect(next)),
                ),
                HttpRouter.add(
                    'GET',
                    '/headers',
                    HttpServerRequest.HttpServerRequest.useSync(({ headers }) => HttpServerResponse.jsonUnsafe({ key: headers['x-api-key'] ?? null, accept: headers['accept'] })),
                ),
            );
            const listen = HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerServer(createServer, { host: '127.0.0.1', port: 0 })), Layer.build, Effect.map(flow(Context.get(HttpServer.HttpServer), Struct.get('address'), HttpServer.formatAddress)));
            const servers = yield* Effect.all({ own: listen, other: listen });
            const last = Option.match(Array.last(via), { onNone: () => servers.own, onSome: (name) => servers[name] });
            const target = Array.reduceRight(via, `${last}/headers`, (next, name) => `${servers[name]}/to?${new URLSearchParams({ next }).toString()}`);
            const client = EgressPolicy.make({ protocols: ['http:'], allowPrivate: true, redirects: 5 }).client(yield* HttpClient.HttpClient);
            const response = yield* client.get(`${servers.own}/to`, { urlParams: { next: target }, headers: { 'x-api-key': 'secret', accept: 'application/json' } });
            assert.deepStrictEqual(yield* response.json, { key, accept: 'application/json' });
        },
        Effect.provide([FetchHttpClient.layer, HttpServer.layerServices]),
    ),
);
