import { Effect, flow, Layer, Schema } from 'effect';
import { HttpRouter, HttpServerResponse } from 'effect/http';
import { OpenRpc, Rpc, RpcGroup } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

type Description = Parameters<typeof OpenRpc.fromRpcGroup>[1];

class Discovery extends RpcGroup.make(Rpc.make('rpc.discover', { payload: Schema.Union([Schema.Tuple([]), Schema.Record(Schema.String, Schema.Never), Schema.Void]), success: Schema.Json })) {
    static readonly layer = <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, description: Description) =>
        this.toLayer(
            Effect.sync(() => OpenRpc.fromRpcGroup(group, description)).pipe(
                Effect.flatMap(toJson),
                Effect.map((document) => ({ 'rpc.discover': () => Effect.succeed(document) })),
            ),
        );

    static readonly layerRoute = <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, { path, ...description }: Description & { readonly path: HttpRouter.PathInput }) => Layer.suspend(() => HttpRouter.add('GET', path, HttpServerResponse.jsonUnsafe(OpenRpc.fromRpcGroup(group, description))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toJson = flow(Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown)), Effect.flatMap(Schema.decodeEffect(Schema.fromJsonString(Schema.Json))), Effect.orDie);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Discovery };
