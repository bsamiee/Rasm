import { createServer } from 'node:http';
import { layer } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { HttpSecurityError } from '@rasm/http/errors';
import { Egress } from '@rasm/http/policy/egress';
import { NodeEgress } from '@rasm/http/policy/egress.node';
import { Context, Effect, Equal, Layer, Number, Option, Ref, Result, Schema } from 'effect';
import { HttpClient, HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import { Dns, IpNetwork, NetAddress } from 'effect/net';

// --- [CONSTANTS] -----------------------------------------------------------------------

const refused = [
    'http://hooks.example.com/in',
    'https://user:pass@hooks.example.com/in',
    'https://hooks.example.com:0/in',
    'https://./',
    'https://localhost/hook',
    'https://local/',
    'https://internal/',
    'https://api.internal/hook',
    'https://127.0.0.1/hook',
    'https://10.0.0.5/hook',
    'https://169.254.169.254/latest/meta-data',
    'https://100.64.0.1/hook',
    'https://[::1]/hook',
    'https://[::ffff:127.0.0.1]/hook',
    'https://[::127.0.0.1]/hook',
    'https://[fec0::1]/hook',
    'https://[2001:db8::1]/hook',
];

// --- [OPERATIONS] ----------------------------------------------------------------------

it('refuses SSRF targets across URL syntax, private and reserved IPv4 and IPv6, CIDR inputs, allowed hosts, and Schema', () => {
    const scoped = Result.getOrThrow(Schema.decodeResult(Egress)({ hosts: ['.bücher.example', '93.184.216.34'], blockedNetworks: ['93.184.216.0/24'] }));
    const schema = Egress.publicOnly.schema();
    assert.strictEqual(Equal.equals(Egress.make({}), Egress.publicOnly), true);
    assert.deepStrictEqual(
        refused.filter((url) => Result.isSuccess(Egress.publicOnly.check(new URL(url)))),
        [],
    );
    assert.strictEqual(Result.isSuccess(Egress.publicOnly.check(new URL('https://hooks.example.com/in'))), true);
    assert.strictEqual(Result.isSuccess(Egress.publicOnly.check(new URL('https://93.184.216.34/in'))), true);
    assert.strictEqual(Result.isSuccess(scoped.check(new URL('https://hooks.bücher.example/in'))), true);
    assert.strictEqual(Result.isFailure(scoped.check(new URL('https://93.184.216.34/in'))), true);
    assert.strictEqual(Result.isSuccess(Schema.decodeResult(schema)('https://hooks.example.com/in')), true);
    assert.strictEqual(Result.isFailure(Schema.decodeResult(schema)('https://127.0.0.1/in')), true);
});

it.live(
    'filters every connect-time resolution, so a name rebinding from an admitted address to a blocked one connects once',
    Effect.fnUntraced(function* () {
        const [hits, answers] = yield* Effect.all([Ref.make(0), Ref.make(['127.0.0.1', '127.0.0.2'])]);
        const served = yield* HttpRouter.serve(HttpRouter.add('GET', '/', hits.pipe(Ref.update(Number.increment), Effect.as(HttpServerResponse.text('ok', { headers: { connection: 'close' } })))), { disableLogger: true, disableListenLog: true }).pipe(
            Layer.provideMerge(layer(createServer, { port: 0, host: '127.0.0.1' })),
            Layer.build,
            Effect.map(Context.get(HttpServer.HttpServer)),
        );
        const port = NetAddress.isInetAddress(served.address) ? served.address.port : 0;
        const rebinding = Dns.make({ lookup: () => Ref.modify(answers, ([next = '127.0.0.2', ...rest]) => [[NetAddress.ipFromStringUnsafe(next)], rest]) });
        const egress = Egress.make({ protocols: ['http:'], allowPrivate: true, blockedNetworks: [IpNetwork.fromStringUnsafe('127.0.0.2/32')] });
        const get = HttpClient.get(`http://rebind.example:${port}/`).pipe(Effect.provide(NodeEgress.layer(egress).pipe(Layer.provide(Layer.succeed(Dns.Dns, rebinding)))));
        const [first, second] = yield* Effect.all([get, Effect.flip(get)]);
        const refusal = Option.fromUndefinedOr(second.reason.cause).pipe(
            Option.filter(Schema.is(HttpSecurityError)),
            Option.map(({ reason }) => reason._tag),
            Option.getOrUndefined,
        );
        assert.deepStrictEqual([first.status, second.reason._tag, refusal, yield* Ref.get(hits)], [200, 'InvalidUrlError', 'Address', 1]);
    }, Effect.scoped),
);
