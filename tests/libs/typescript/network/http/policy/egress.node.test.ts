import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertTrue } from '@effect/vitest/utils';
import { HttpSecurityError } from '@rasm/http/errors';
import { Egress } from '@rasm/http/policy/egress';
import { NodeEgress } from '@rasm/http/policy/egress.node';
import { Effect, Layer, Number, Ref, Tuple } from 'effect';
import { HttpClient, HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import { Dns, IpNetwork, NetAddress } from 'effect/net';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'NodeEgress connects to the admitted address of a mixed answer and refuses the host once it resolves to blocked addresses alone',
    Effect.fnUntraced(function* () {
        const requests = yield* Ref.make(0);
        yield* HttpRouter.serve(HttpRouter.add('GET', '/', requests.pipe(Ref.update(Number.increment), Effect.as(HttpServerResponse.empty({ headers: { connection: 'close' } })))), { disableLogger: true, disableListenLog: true }).pipe(Layer.build);
        const address = yield* HttpServer.HttpServer.useSync((server) => server.address);
        assertTrue(NetAddress.isInetAddress(address));

        const answers = yield* Ref.make([['127.0.0.2', '127.0.0.1'], ['127.0.0.2']]);
        const dns = Dns.make({ lookup: () => Ref.modify(answers, ([next = [], ...rest]) => Tuple.make(next.map(NetAddress.ipFromStringUnsafe), rest)) });
        const egress = Egress.make({ protocols: ['http:'], allowPrivate: true, blockedNetworks: [IpNetwork.fromStringUnsafe('127.0.0.2/32')] });
        const get = HttpClient.get(`http://rebind.example:${address.port}/`).pipe(Effect.provide(Layer.provide(NodeEgress.layer(egress), Layer.succeed(Dns.Dns, dns))));

        assert.strictEqual((yield* get).status, 204);
        const refused = yield* Effect.flip(get);
        assertInstanceOf(refused.reason.cause, HttpSecurityError);
        assert.deepStrictEqual(refused.reason.cause.reason, { _tag: 'Address', address: '127.0.0.2' });
        assert.strictEqual(yield* Ref.get(requests), 1);
    }, Effect.provide(layerTest)),
);
