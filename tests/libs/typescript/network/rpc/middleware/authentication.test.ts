import { assert, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Authentication } from '@rasm/rpc/middleware/authentication';
import { Context, Effect, Function, Layer, Record, Redacted, Schema, Struct } from 'effect';
import { Rpc, RpcGroup, RpcTest } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

class CurrentUser extends Context.Service<CurrentUser, { readonly id: string }>()('@rasm/test-rpc/middleware/authentication.test/CurrentUser') {}
class Sessions extends Context.Service<Sessions, Record.ReadonlyRecord<string, { readonly id: string }>>()('@rasm/test-rpc/middleware/authentication.test/Sessions') {}

// --- [FIXTURES] ------------------------------------------------------------------------

class UserAuth extends Authentication<UserAuth>()('@rasm/test-rpc/middleware/authentication.test/UserAuth', { provides: CurrentUser }) {}
const Accounts = RpcGroup.make(Rpc.make('whoami', { success: Schema.String })).middleware(UserAuth);

const handlers = Accounts.toLayer({ whoami: () => CurrentUser.useSync(Struct.get('id')) });

// --- [TESTS] ---------------------------------------------------------------------------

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
        const verified = UserAuth.layer((token) => Sessions.use((sessions) => Effect.fromOption(Record.get(sessions, Redacted.value(token)), () => RpcError.of({ _tag: 'Unauthorized' }, 'whoami'))));
        const client = yield* RpcTest.makeClient(Accounts).pipe(Effect.provide([handlers, verified.pipe(Layer.provide(Layer.succeed(Sessions, { secret: { id: 'user-42' } })))]));
        assert.strictEqual(yield* Effect.match(client.whoami(undefined, { headers: { authorization } }), { onSuccess: Function.identity, onFailure: ({ reason }) => reason._tag }), answer);
    }),
);

it.effect.each([
    { credential: undefined, header: 'authorization', sent: 'Bearer secret' },
    { credential: { scheme: 'Token' }, header: 'authorization', sent: 'Token secret' },
    { credential: { header: 'x-api-key' }, header: 'x-api-key', sent: 'secret' },
])(
    'client sends its credential as $header: $sent, and the server reads it there',
    Effect.fnUntraced(function* ({ credential, header, sent }) {
        class Keyed extends Authentication<Keyed>()('@rasm/test-rpc/middleware/authentication.test/Keyed', { provides: CurrentUser, credential }) {}
        const Keys = RpcGroup.make(Rpc.make('whoami', { success: Schema.String })).middleware(Keyed);
        const answers = Keys.toLayer({ whoami: (_, { headers }) => CurrentUser.useSync(({ id }) => `${id} in ${headers[header]}`) });
        const client = yield* RpcTest.makeClient(Keys).pipe(Effect.provide([answers, Keyed.layer((token) => Effect.succeed({ id: Redacted.value(token) })), Keyed.layerClient(Redacted.make('secret'))]));
        assert.strictEqual(yield* client.whoami(), `secret in ${sent}`);
    }),
);

it.effect(
    'client fails the call when its credential cannot be read',
    Effect.fnUntraced(function* () {
        const expired = RpcError.of({ _tag: 'Unauthorized', detail: 'session expired' }, 'whoami');
        const client = yield* RpcTest.makeClient(Accounts).pipe(Effect.provide([handlers, UserAuth.layerRequest(() => Effect.succeed({ id: 'anonymous' })), UserAuth.layerClient(expired)]));
        assert.strictEqual(yield* Effect.flip(client.whoami()), expired);
    }),
);
