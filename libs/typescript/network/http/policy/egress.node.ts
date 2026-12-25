import type { LookupFunction } from 'node:net';
import { layerUndiciOptions } from '@effect/platform-node/NodeHttpClient';
import { Array, Cause, type Config, Effect, Exit, Layer, Option, type Record } from 'effect';
import type { HttpClient } from 'effect/http';
import { Dns, NetAddress } from 'effect/net';
import { HttpError } from '#/errors';
import { Egress } from '#/policy/egress';

// --- [VALUES] --------------------------------------------------------------------------

const families: Record.ReadonlyRecord<string, NetAddress.IpFamily | undefined> = { 4: 'IPv4', 6: 'IPv6', IPv4: 'IPv4', IPv6: 'IPv6' };

// --- [COMPOSITION] ---------------------------------------------------------------------

const NodeEgress = {
    layer: (policy: ConstructorParameters<typeof Egress>[0]): Layer.Layer<HttpClient.HttpClient, never, Dns.Dns> =>
        Effect.map(Effect.all([Dns.Dns, Effect.context<never>()]), ([dns, context]) => {
            const egress = Egress.make(policy);
            return Egress.layer(egress).pipe(
                Layer.provide(
                    layerUndiciOptions({
                        connect: {
                            lookup: ((hostname, { family = 0, all = false }, callback) => {
                                const admitted = Effect.flatMap(dns.lookup(hostname, { family: families[family] }), (addresses) =>
                                    Array.match(
                                        addresses.filter((address) => egress.allows(address)),
                                        { onEmpty: () => HttpError.of({ _tag: 'Address', address: addresses.map(NetAddress.formatIp).join(' ') }, hostname), onNonEmpty: Effect.succeed },
                                    ),
                                ).pipe(Effect.map(Array.map((address) => ({ address: NetAddress.formatIp(address), family: NetAddress.match(address, { onIpv4: () => 4, onIpv6: () => 6 }) }))));
                                Effect.runCallbackWith(context)(admitted, {
                                    onExit: Exit.match({
                                        onFailure: (cause) =>
                                            callback(
                                                cause.pipe(
                                                    Cause.findErrorOption,
                                                    Option.getOrElse(() => new Cause.UnknownError(cause)),
                                                ),
                                                [],
                                            ),
                                        onSuccess: (addresses) => (all ? callback(null, addresses) : callback(null, addresses[0].address, addresses[0].family)),
                                    }),
                                });
                            }) satisfies LookupFunction,
                        },
                    }),
                ),
            );
        }).pipe(Layer.unwrap),
    layerConfig: (policy: Config.Config<Egress>): Layer.Layer<HttpClient.HttpClient, Config.ConfigError, Dns.Dns> =>
        policy.pipe(
            Effect.map((egress) => NodeEgress.layer(egress)),
            Layer.unwrap,
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeEgress };
