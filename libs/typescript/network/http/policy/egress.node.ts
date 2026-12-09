import type { LookupFunction } from 'node:net';
import { layerUndiciOptions } from '@effect/platform-node/NodeHttpClient';
import { Array, Cause, Effect, Exit, Layer, Match, Result } from 'effect';
import { HttpClient } from 'effect/http';
import { Dns, NetAddress } from 'effect/net';
import { HttpSecurityError } from '#/errors';
import type { Egress } from '#/policy/egress';

// --- [OPERATIONS] ----------------------------------------------------------------------

const NodeEgress = {
    layer: (egress: Egress): Layer.Layer<HttpClient.HttpClient, never, Dns.Dns> =>
        Effect.all([Dns.Dns, Effect.context<never>()]).pipe(
            Effect.map(([dns, context]) =>
                HttpClient.HttpClient.pipe(
                    Effect.map((client) => egress.client(client)),
                    Layer.effect(HttpClient.HttpClient),
                    Layer.provide(
                        layerUndiciOptions({
                            connect: {
                                lookup: ((hostname, options, callback) => {
                                    Effect.runCallbackWith(context)(
                                        dns
                                            .lookup(hostname, {
                                                family: Match.value(options.family).pipe(
                                                    Match.whenOr(4, 'IPv4', () => 'IPv4' as const),
                                                    Match.whenOr(6, 'IPv6', () => 'IPv6' as const),
                                                    Match.orElse(() => undefined),
                                                ),
                                            })
                                            .pipe(
                                                Effect.flatMap((addresses) =>
                                                    Array.match(
                                                        addresses.filter((address) => egress.allows(address)),
                                                        { onEmpty: () => HttpSecurityError.of({ _tag: 'Address', address: addresses.map(NetAddress.formatIp).join(' ') }, hostname), onNonEmpty: Effect.succeed },
                                                    ),
                                                ),
                                                Effect.map(Array.map((address) => ({ address: NetAddress.formatIp(address), family: NetAddress.match(address, { onIpv4: () => 4, onIpv6: () => 6 }) }))),
                                                Effect.result,
                                            ),
                                        {
                                            onExit: Exit.match({
                                                onFailure: (cause) => callback(new Cause.UnknownError(Cause.squash(cause), `lookup of ${hostname} ended`), []),
                                                onSuccess: Result.match({
                                                    onFailure: (error) => callback(error, []),
                                                    onSuccess: (admitted) => (options.all === true ? callback(null, admitted) : callback(null, admitted[0].address, admitted[0].family)),
                                                }),
                                            }),
                                        },
                                    );
                                }) satisfies LookupFunction,
                            },
                        }),
                    ),
                ),
            ),
            Layer.unwrap,
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeEgress };
