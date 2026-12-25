import { Effect } from 'effect';
import { type Rpc, RpcClient, type RpcGroup } from 'effect/rpc';
import { guardClient } from '#/guard-client';

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeClient = <Rpcs extends Rpc.Any, Breaker extends Parameters<typeof guardClient>[2]['circuitBreaker'] = undefined>(
    group: RpcGroup.RpcGroup<Rpcs>,
    { metrics = {}, circuitBreaker, ...options }: Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'> & { readonly metrics?: Parameters<typeof guardClient>[2]['metrics']; readonly circuitBreaker?: Breaker | undefined } = {},
) => Effect.map(RpcClient.make(group, options), (client) => guardClient(group, client, { metrics, circuitBreaker }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeClient };
