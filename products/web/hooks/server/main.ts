import { PgClient } from '@effect/sql-pg';
import { serve } from '@rasm/web-hosting/server';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Receiver } from '@rasm/webhooks/receiver';
import { Cause, Effect, Layer, Predicate, Record, Schema } from 'effect';
import { PersistedQueue } from 'effect/persistence';
import hosting from '#/hosting.config';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeTailscaleEvent = Schema.encodeEffect(Tailscale.payload.value);
const isTailscaleWarning = Tailscale.payload.value.isAnyOf(['KeyExpiry', 'Policy', 'Misconfiguration']);

// --- [COMPOSITION] ---------------------------------------------------------------------

export default serve(hosting, ({ POSTGRES_URL, TAILSCALE_WEBHOOK_SECRET }) =>
    Receiver.layerRouter([
        Effect.gen(function* () {
            const queue = yield* PersistedQueue.make({ name: 'tailscale', schema: Tailscale.payload });
            yield* queue
                .take((events, { id }) =>
                    Effect.forEach(
                        events,
                        Effect.fnUntraced(function* (event) {
                            const { data, ...fields } = yield* Effect.orDie(encodeTailscaleEvent(event));
                            yield* Effect.annotateLogs(
                                (isTailscaleWarning(event) ? Effect.logWarning : Effect.logInfo)('Webhook event'),
                                Record.mapKeys<string, unknown, string>({ ...data, ...fields }, (field) => `tailscale.${field}`),
                            );
                        }),
                        { discard: true },
                    ).pipe(Effect.annotateLogs({ 'webhook.sender': 'tailscale', 'webhook.id': id }), Effect.withSpan('tailscale delivery')),
                )
                .pipe(Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), Effect.logWarning), Effect.forever, Effect.forkScoped);
            return yield* Receiver.mount(Tailscale, { path: '/tailscale', secrets: [TAILSCALE_WEBHOOK_SECRET], handle: ({ id, event }) => queue.offer(event, { id }) });
        }),
    ]).pipe(Layer.provide(PersistedQueue.layer.pipe(Layer.merge(PersistedQueue.layerCleanup()), Layer.provide(PersistedQueue.layerStoreSql()))), Layer.provide(PgClient.layer({ url: POSTGRES_URL }))),
);
