import { lookup } from 'node:dns';
import type { LookupFunction } from 'node:net';
import { layerUndiciOptions } from '@effect/platform-node/NodeHttpClient';
import { Array, Effect, Function, Layer, Option, Result, Struct } from 'effect';
import { HttpClient } from 'effect/http';
import { NetAddress } from 'effect/net';
import type { Egress } from '#/egress';
import { HttpSecurityError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const NodeEgress = {
    layer: (egress: Egress): Layer.Layer<HttpClient.HttpClient> =>
        HttpClient.HttpClient.pipe(
            Effect.map((client) => egress.client(client)),
            Layer.effect(HttpClient.HttpClient),
            Layer.provide(
                layerUndiciOptions({
                    connect: {
                        lookup: ((hostname, options, callback) => {
                            lookup(hostname, { ...options, all: true }, (error, addresses) => {
                                Option.match(Option.fromNullishOr(error), {
                                    onSome: (failure) => callback(failure, []),
                                    onNone: () => {
                                        const admitted = addresses.filter(({ address }) => Result.match(NetAddress.ipFromString(address), { onFailure: Function.constFalse, onSuccess: (ip) => egress.admits(ip) }));
                                        Array.match(admitted, {
                                            onEmpty: () => callback(HttpSecurityError.of({ _tag: 'Address', address: addresses.map(Struct.get('address')).join(' ') }, hostname), []),
                                            onNonEmpty: ([first]) => (options.all === true ? callback(null, admitted) : callback(null, first.address, first.family)),
                                        });
                                    },
                                });
                            });
                        }) satisfies LookupFunction,
                    },
                }),
            ),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeEgress };
