import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { ChatDispatchError } from '@rasm/chat/errors';
import { TenantRouter } from '@rasm/chat/tenant-router';
import { Context, Duration, Effect, Layer, Number, Option, Ref } from 'effect';
import { Chat, ChatTest, ChatThread } from 'effect/chat';
import { TestClock } from 'effect/testing';

// --- [SERVICES] ------------------------------------------------------------------------

class Tenant extends Context.Service<Tenant, string>()('@rasm/test-chat/tenant-router.test/Tenant') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const key = (platform: string, tenantId: string) => new TenantRouter.Key({ platform, tenantId });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { label: 'non-empty tenant', resolved: Option.some('workspace'), expected: Option.some(key('slack', 'workspace')) },
    { label: 'absent tenant', resolved: Option.none(), expected: Option.none() },
    { label: 'empty tenant', resolved: Option.some(''), expected: Option.none() },
])('derives a tenant key from a thread when extraction returns $label', ({ resolved, expected }) => {
    const slack = ChatThread.make('slack', 'workspace/channel');
    assert.deepStrictEqual(
        TenantRouter.Key.fromThread(slack, () => resolved),
        expected,
    );
});

it.effect(
    'gives each platform and tenant pair its own layer and a Chat over its adapter',
    Effect.fnUntraced(function* () {
        const router = yield* TenantRouter.make(({ platform, tenantId }) => Layer.succeed(Tenant, `${platform}/${tenantId}`).pipe(Layer.merge(ChatTest.layer({ platform })), Effect.succeedSome));
        const served = yield* Effect.forEach([key('slack', 'one'), key('slack', 'two'), key('discord', 'one')], (routed) => Effect.all([Tenant.use(Effect.succeed), Chat.Chat.use((chat) => chat.descriptor(routed.platform)).pipe(Effect.map(({ platform }) => platform))]).pipe(Effect.provide(router.get(routed))));
        assert.deepStrictEqual(served, [
            ['slack/one', 'slack'],
            ['slack/two', 'slack'],
            ['discord/one', 'discord'],
        ]);
    }),
);

it.effect(
    'keeps an unused tenant built for its idle time to live and rebuilds it afterwards',
    Effect.fnUntraced(function* () {
        const builds = yield* Ref.make(0);
        const router = yield* TenantRouter.make(({ tenantId }) => builds.pipe(Ref.update(Number.increment), Effect.as(Option.some(Layer.succeed(Tenant, tenantId)))), { idleTimeToLive: '1 minute' });
        const buildsAfter = Effect.fnUntraced(function* (idle: Duration.Duration) {
            yield* TestClock.adjust(idle);
            yield* Tenant.use(Effect.succeed).pipe(Effect.provide(router.get(key('slack', 'one'))));
            return yield* Ref.get(builds);
        });
        assert.deepStrictEqual(yield* Effect.forEach([Duration.zero, Duration.seconds(59), Duration.seconds(61)], buildsAfter), [1, 1, 2]);
    }),
);

it.effect(
    'fails with UnknownTenant when no layer resolves for a key',
    Effect.fnUntraced(function* () {
        const router = yield* TenantRouter.make(() => Effect.succeedNone);
        const error = yield* router.get(key('slack', 'unknown')).pipe(Layer.build, Effect.flip);
        assertInstanceOf(error, ChatDispatchError);
        assert.deepStrictEqual(error.reason, { _tag: 'UnknownTenant', platform: 'slack', tenantId: 'unknown' });
        assert.strictEqual(error.subject, 'tenant-router');
    }),
);
