import { assert, it } from '@effect/vitest';
import { TenantRouter } from '@rasm/chat/tenant-router';
import { Context, Effect, Layer, Option } from 'effect';
import { ChatThread } from 'effect/chat';

// --- [SERVICES] ------------------------------------------------------------------------

class Tenant extends Context.Service<Tenant, string>()('@rasm/test-chat/tenant-router.test/Tenant') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const key = (platform: string, tenantId: string) => new TenantRouter.Key({ platform, tenantId });

it.effect(
    'derives a tenant from a thread, then isolates routing by tenant and platform',
    Effect.fnUntraced(function* () {
        const slack = ChatThread.make('slack', 'workspace/channel');
        const source = TenantRouter.Key.fromThread(slack, () => Option.some('workspace'));
        assert.deepStrictEqual(source, Option.some(new TenantRouter.Key({ platform: 'slack', tenantId: 'workspace' })));
        assert.deepStrictEqual(
            TenantRouter.Key.fromThread(slack, () => Option.none()),
            Option.none(),
        );
        assert.deepStrictEqual(
            TenantRouter.Key.fromThread(slack, () => Option.some('')),
            Option.none(),
        );
        const router = yield* TenantRouter.make(({ platform, tenantId }) => Effect.succeed(tenantId === 'unknown' ? Option.none() : Option.some(Layer.succeed(Tenant, `${platform}/${tenantId}`))));
        assert.strictEqual(yield* Tenant.use(Effect.succeed).pipe(Effect.provide(router.get(key('slack', 'one')))), 'slack/one');
        assert.strictEqual(yield* Tenant.use(Effect.succeed).pipe(Effect.provide(router.get(key('slack', 'two')))), 'slack/two');
        assert.strictEqual(yield* Tenant.use(Effect.succeed).pipe(Effect.provide(router.get(key('discord', 'one')))), 'discord/one');
        const error = yield* Effect.flip(Tenant.use(Effect.succeed).pipe(Effect.provide(router.get(key('slack', 'unknown')))));
        assert.deepStrictEqual(error.reason, { _tag: 'UnknownTenant', platform: 'slack', tenantId: 'unknown' });
    }),
);
