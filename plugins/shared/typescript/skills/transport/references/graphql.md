# [TRANSPORT_GRAPHQL]

Typed GraphQL queries, mutations, subscriptions, pagination, request batching, and schema codegen in `effect/graphql`.

## [01]-[OPERATIONS_AND_PROTOCOLS]

| [INDEX] | [MODULE]                    | [CAPABILITY]                                                                   |
| :-----: | :-------------------------- | :----------------------------------------------------------------------------- |
|  [01]   | `GraphQL`                   | `query`, `mutation`, `subscription`, `otherTypename`, `enumLiterals`           |
|  [02]   | `GraphQLGroup`              | Aggregates typed GraphQL operations into one service contract                  |
|  [03]   | `GraphQLClient`             | `make`, `pages`, `items`, `defaultSubscriptionRetry`, `makeTest`, `layerTest`  |
|  [04]   | `GraphQLProtocol`           | `layerHttp`, `makeHttp`, `layerWebSocket`, `makeWebSocket`, `ExecutionResult`  |
|  [05]   | `GraphQLResolver`           | `request`, `ordered`, `findById`, `aliased` batched `RequestResolver` builders |
|  [06]   | `GraphQLMiddleware`         | `Service` and `mapRequest` for outgoing auth headers, tracing, and overrides   |
|  [07]   | `GraphQLClientError`        | Typed network, protocol, GraphQL error-array, and schema decode failures       |
|  [08]   | `@effect/graphql-generator` | Generates typed `GraphQL` modules from SDL schemas and `.graphql` documents    |

- Use `GraphQL.otherTypename` on union selections to decode unknown future server types safely instead of failing response decoding
- Use `GraphQL.enumLiterals` for GraphQL enum refinements and attach auth or tenant headers via `GraphQLMiddleware.mapRequest`

## [02]-[CLIENT_PAGINATION_AND_RESOLVERS]

- Drive cursor pagination with `GraphQLClient.pages` (per-page stream) or `GraphQLClient.items` (flattened stream) instead of manual loops
- Provide `GraphQLProtocol.layerHttp` for queries/mutations and `layerWebSocket` with `defaultSubscriptionRetry` for subscriptions
- Batch concurrent reads into single round-trips via `GraphQLResolver.findById`, `ordered`, `aliased`, or `request`
- Construct `GraphQLClient.make(Group)` once inside a `Context.Service` layer rather than recreating clients on every operation call

```ts
import { Context, Effect, Layer, Schema } from 'effect';
import { GraphQL, GraphQLClient, GraphQLGroup } from 'effect/graphql';

class Order extends Schema.Class<Order, { readonly brand: unique symbol }>('Order')({
    id: Schema.String,
    total: Schema.Number,
}) {}

const FindOrder = GraphQL.query('FindOrder', {
    document: 'query FindOrder($id: ID!) { order(id: $id) { id total } }',
    variables: { id: Schema.String },
    result: Schema.Struct({ order: Schema.NullOr(Order) }),
});

const OrderGroup = GraphQLGroup.make(FindOrder);

class OrderClient extends Context.Service<OrderClient>()('@scope/orders/OrderClient', {
    make: Effect.gen(function* () {
        const client = yield* GraphQLClient.make(OrderGroup);
        return {
            find: Effect.fnUntraced(function* (id: string) {
                return yield* client.FindOrder({ id });
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(OrderClient, OrderClient.make);
}

export { OrderClient };
```
