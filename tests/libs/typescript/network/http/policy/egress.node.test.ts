import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { HttpSecurityError } from '@rasm/http/errors';
import { Egress } from '@rasm/http/policy/egress';
import { NodeEgress } from '@rasm/http/policy/egress.node';
import { Array, Context, Effect, Layer, Number, Option, Ref, Schema, Tuple } from 'effect';
import { HttpClient, HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import { Dns, IpNetwork, NetAddress } from 'effect/net';

// --- [OPERATIONS] ----------------------------------------------------------------------

const securityReason = (cause: unknown) =>
    Option.fromUndefinedOr(cause).pipe(
        Option.filter(Schema.is(HttpSecurityError)),
        Option.map(({ reason }) => reason._tag),
        Option.getOrUndefined,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'NodeEgress filters connect-time DNS rebinding, mixed public/private address lists, and IPv6/family requests',
    Effect.fnUntraced(function* () {
        const [hits, answers] = yield* Effect.all([Ref.make(0), Ref.make<readonly (readonly string[])[]>([['127.0.0.2', '127.0.0.1'], ['127.0.0.2']])]);
        const seenFamilies = yield* Ref.make<readonly ('IPv4' | 'IPv6' | undefined)[]>([]);
        const served = yield* HttpRouter.serve(HttpRouter.add('GET', '/', hits.pipe(Ref.update(Number.increment), Effect.as(HttpServerResponse.text('ok', { headers: { connection: 'close' } })))), { disableLogger: true, disableListenLog: true }).pipe(
            Layer.provideMerge(layerTest),
            Layer.build,
            Effect.map(Context.get(HttpServer.HttpServer)),
        );
        const port = NetAddress.isInetAddress(served.address) ? served.address.port : 0;
        const rebinding = Dns.make({ lookup: (_host, family) => Ref.update(seenFamilies, Array.append(family)).pipe(Effect.andThen(Ref.modify(answers, ([next = ['127.0.0.2'], ...rest]) => Tuple.make(next.map(NetAddress.ipFromStringUnsafe), rest)))) });
        const egress = Egress.make({ protocols: ['http:'], allowPrivate: true, blockedNetworks: [IpNetwork.fromStringUnsafe('127.0.0.2/32')] });
        const get = HttpClient.get(`http://rebind.example:${port}/`).pipe(Effect.provide(NodeEgress.layer(egress).pipe(Layer.provide(Layer.succeed(Dns.Dns, rebinding)))));
        const [first, second] = yield* Effect.all([get, Effect.flip(get)]);

        assert.deepStrictEqual([first.status, second.reason._tag, securityReason(second.reason.cause), yield* Ref.get(hits)], [200, 'InvalidUrlError', 'Address', 1]);
        assert.isAtLeast((yield* Ref.get(seenFamilies)).length, 2);
    }, Effect.scoped),
);
