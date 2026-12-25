import { Data, type Effect, Iterable } from 'effect';
import type { Rpc, RpcClient, RpcClientError, RpcGroup } from 'effect/rpc';
import type { Socket } from 'effect/socket';

// --- [TYPES] ---------------------------------------------------------------------------

class Peer<Rpcs extends Rpc.Any, Identity = undefined, Client = RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>> extends Data.Class<{
    readonly key: string;
    readonly identity: Identity;
    readonly requests: ReadonlySet<string>;
    readonly client: Client;
    readonly disconnect: (close?: Socket.CloseEvent) => Effect.Effect<void>;
}> {
    serves<Sub extends Rpc.Any>(group: RpcGroup.RpcGroup<Sub>): boolean {
        return !Iterable.some(group.requests.keys(), (tag) => !this.requests.has(tag));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Peer };
