import { assert, describe, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Auth } from '@rasm/rpc/middleware/auth';
import { Context, Effect, Layer, Option, Schema } from 'effect';
import { Rpc, RpcGroup, RpcMiddleware, RpcTest } from 'effect/rpc';

// --- [SERVICES] ------------------------------------------------------------------------

class CurrentUser extends Context.Service<CurrentUser, { readonly id: string }>()('@rasm/test-rpc/middleware/auth.test/CurrentUser') {}
class TokenStore extends Context.Service<TokenStore, { readonly lookup: (token: string) => Effect.Effect<Option.Option<string>> }>()('@rasm/test-rpc/middleware/auth.test/TokenStore') {}

// --- [MODELS] --------------------------------------------------------------------------

const UserAuth = Auth(CurrentUser, '@rasm/test-rpc/middleware/auth.test/UserAuth');

const AuthRpcs = RpcGroup.make(Rpc.make('whoami', { success: Schema.String }).middleware(UserAuth));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Auth, () => {
    it.effect.each([
        { token: 'secret', options: {}, expected: { _tag: 'Success', value: 'user-42' } },
        { token: 'wrong', options: {}, expected: { _tag: 'Unauthorized', detail: 'unknown token' } },
        { token: 'secret', options: { header: 'x-token' }, expected: { _tag: 'Unauthorized', detail: 'missing authorization header' } },
        { token: 'secret', options: { scheme: 'Basic' }, expected: { _tag: 'Unauthorized', detail: 'invalid bearer token' } },
    ] as const)(
        'authenticates bearer tokens with options $options and returns $expected._tag',
        Effect.fnUntraced(function* ({ token, options, expected }) {
            const store = Layer.succeed(TokenStore)({ lookup: (candidate) => Effect.succeed(candidate === 'secret' ? Option.some('user-42') : Option.none()) });
            const serverAuth = Layer.effect(
                UserAuth,
                UserAuth.bearer(
                    Effect.fnUntraced(function* (candidate, context) {
                        const tokens = yield* TokenStore;
                        return yield* Option.match(yield* tokens.lookup(candidate), { onNone: () => RpcError.of({ _tag: 'Unauthorized', detail: 'unknown token' }, context.rpc._tag), onSome: (id) => Effect.succeed({ id }) });
                    }),
                ),
            ).pipe(Layer.provide(store));
            const handlers = AuthRpcs.toLayer({ whoami: () => CurrentUser.use((user) => Effect.succeed(user.id)) });
            const client = yield* RpcTest.makeClient(AuthRpcs).pipe(Effect.provide([handlers, serverAuth, RpcMiddleware.layerClient(UserAuth, UserAuth.client(token, options))]));
            const actual = yield* Effect.match(client.whoami(), { onSuccess: (value) => ({ _tag: 'Success', value }), onFailure: (error) => error.reason });
            assert.deepStrictEqual(actual, expected);
        }, Effect.scoped),
    );
});
