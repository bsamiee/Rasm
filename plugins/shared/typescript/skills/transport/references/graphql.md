# [TRANSPORT_GRAPHQL]

Operations against a GraphQL server, each typed by schemas for its variables and result.

## [01]-[OPERATIONS_AND_PROTOCOLS]

`effect/graphql` covers the client side:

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

- `GraphQL.otherTypename` decodes a union member a server adds later, and `GraphQL.enumLiterals` an enum value

## [02]-[CLIENT_PAGINATION_AND_RESOLVERS]

Clients come from a group once, inside a service that names what callers ask for:

```ts
import { Context, Effect, flow, Layer, Schema } from 'effect';
import { GraphQL, GraphQLClient, GraphQLGroup, GraphQLResolver } from 'effect/graphql';

const Order = Schema.Struct({ id: Schema.String, total: Schema.Finite });

const FindOrders = GraphQL.query('FindOrders', {
    document: 'query FindOrders($ids: [ID!]!) { orders(ids: $ids) { id total } }',
    variables: { ids: Schema.Array(Schema.String) },
    result: Schema.Struct({ orders: Schema.Array(Order) }),
});

const ListOrders = GraphQL.query('ListOrders', {
    document: 'query ListOrders($after: String) { history(after: $after) { nodes { id total } pageInfo { hasNextPage endCursor } } }',
    variables: { after: Schema.optionalKey(Schema.String) },
    result: Schema.Struct({
        history: Schema.Struct({
            nodes: Schema.Array(Order),
            pageInfo: Schema.Struct({ hasNextPage: Schema.Boolean, endCursor: Schema.NullOr(Schema.String) }),
        }),
    }),
});

class Orders extends Context.Service<Orders>()('@app/Orders', {
    make: Effect.map(GraphQLClient.make(GraphQLGroup.make(FindOrders, ListOrders)), (client) => {
        const byId = GraphQLResolver.findById(client.FindOrders, {
            variables: (ids: ReadonlyArray<string>) => ({ ids }),
            path: ['orders'],
            key: ({ id }) => id,
        });
        return {
            find: (id: string) => GraphQLResolver.request(id, byId),
            history: GraphQLClient.items(client.ListOrders, { variables: {}, connection: ({ history }) => history }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}
```

- `findById` batches concurrent reads into one request and matches answers by key, `ordered` by position, and `aliased` by one alias per call
- `items` streams nodes across pages, and `pages` streams whole connections
- `GraphQLProtocol.layerHttp` runs queries and mutations, and `layerWebSocket` subscriptions
- `GraphQLMiddleware.mapRequest` adds credentials or tenant headers to each request of a group
