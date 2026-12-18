import { assert, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Auth } from '@rasm/rpc/middleware/auth';
import { Context, Effect, Function, Layer, Record, Schema, Struct } from 'effect';
import { Headers } from 'effect/http';
import { Rpc, RpcGroup, RpcMiddleware, RpcTest } from 'effect/rpc';

// --- [SERVICES] ------------------------------------------------------------------------

class CurrentUser extends Context.Service<CurrentUser, { readonly id: string }>()('@rasm/test-rpc/middleware/auth.test/CurrentUser') {}
class Sessions extends Context.Service<Sessions, Record.ReadonlyRecord<string, { readonly id: string }>>()('@rasm/test-rpc/middleware/auth.test/Sessions') {}

// --- [MODELS] --------------------------------------------------------------------------

const UserAuth = Auth(CurrentUser, '@rasm/test-rpc/middleware/auth.test/UserAuth');
const Accounts = RpcGroup.make(Rpc.make('whoami', { success: Schema.String })).middleware(UserAuth);

// --- [OPERATIONS] ----------------------------------------------------------------------

const handlers = Accounts.toLayer({ whoami: () => CurrentUser.useSync(Struct.get('id')) });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { authorization: 'Bearer secret', answer: 'user-42' },
    { authorization: 'bEARER   secret ', answer: 'user-42' },
    { authorization: 'Bearer unknown', answer: 'Unauthorized' },
    { authorization: 'Bearer SECRET', answer: 'Unauthorized' },
    { authorization: 'Bearer', answer: 'Unauthorized' },
    { authorization: 'Bearer secret extra', answer: 'Unauthorized' },
    { authorization: 'Bearersecret', answer: 'Unauthorized' },
    { authorization: 'Basic secret', answer: 'Unauthorized' },
    { authorization: '', answer: 'Unauthorized' },
    { authorization: undefined, answer: 'Unauthorized' },
])(
    'bearer answers authorization "$authorization" with $answer',
    Effect.fnUntraced(function* ({ authorization, answer }) {
        const verified = UserAuth.bearer((token) => Sessions.use((sessions) => Effect.fromOption(Record.get(sessions, token), () => RpcError.of({ _tag: 'Unauthorized' }, 'whoami'))));
        const client = yield* RpcTest.makeClient(Accounts).pipe(Effect.provide([handlers, Layer.effect(UserAuth, verified).pipe(Layer.provide(Layer.succeed(Sessions, { secret: { id: 'user-42' } })))]));
        assert.strictEqual(yield* Effect.match(client.whoami(undefined, { headers: { authorization } }), { onSuccess: Function.identity, onFailure: ({ reason }) => reason._tag }), answer);
    }),
);

it.effect.each([
    { options: undefined, header: 'authorization', sent: 'Bearer secret' },
    { options: { scheme: 'Token' }, header: 'authorization', sent: 'Token secret' },
    { options: { header: 'x-api-key' }, header: 'x-api-key', sent: 'secret' },
])(
    'client sends its credential as $header: $sent',
    Effect.fnUntraced(function* ({ options, header, sent }) {
        const echoed = UserAuth.server(({ headers }) => Effect.fromOption(Headers.get(headers, header), () => RpcError.of({ _tag: 'Unauthorized' }, 'whoami')).pipe(Effect.map((id) => ({ id }))));
        const client = yield* RpcTest.makeClient(Accounts).pipe(Effect.provide([handlers, Layer.effect(UserAuth, echoed), RpcMiddleware.layerClient(UserAuth, UserAuth.client(Effect.succeed('secret'), options))]));
        assert.strictEqual(yield* client.whoami(), sent);
    }),
);

it.effect(
    'client fails the call when its credential cannot be read',
    Effect.fnUntraced(function* () {
        const expired = RpcError.of({ _tag: 'Unauthorized', detail: 'session expired' }, 'whoami');
        const client = yield* RpcTest.makeClient(Accounts).pipe(
            Effect.provide([
                handlers,
                Layer.succeed(
                    UserAuth,
                    UserAuth.of((effect) => Effect.provideService(effect, CurrentUser, { id: 'anonymous' })),
                ),
                RpcMiddleware.layerClient(UserAuth, UserAuth.client(expired)),
            ]),
        );
        assert.strictEqual(yield* Effect.flip(client.whoami()), expired);
    }),
);
