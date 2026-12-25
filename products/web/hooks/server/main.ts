import { drainQueue } from '@rasm/web-hosting/drain-queue';
import { WebHost } from '@rasm/web-hosting/host';
import { serveApp } from '@rasm/web-hosting/serve';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Effect, Layer, Record, Schema } from 'effect';
import { PersistedQueue } from 'effect/persistence';
import hosting from '#/hosting.config';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeTailscaleEvent = Schema.encodeEffect(Tailscale.payload.value);
const isTailscaleWarning = Tailscale.payload.value.isAnyOf(['KeyExpiry', 'Policy', 'Misconfiguration']);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

export default serveApp(hosting, ({ QUEUE, TAILSCALE_WEBHOOK_SECRET: { path, secret } }, schedules) =>
    Effect.gen(function* () {
        const queue = yield* PersistedQueue.make({ name: 'tailscale', schema: Tailscale.payload });
        const drain = drainQueue(
            queue,
            (events, { id, attempts }) =>
                Effect.forEach(
                    events,
                    Effect.fnUntraced(function* (event) {
                        const { data, ...fields } = yield* Effect.orDie(encodeTailscaleEvent(event));
                        yield* Effect.annotateLogs(
                            (isTailscaleWarning(event) ? Effect.logWarning : Effect.logInfo)('Webhook event delivered'),
                            Record.mapKeys<string, unknown, string>({ ...data, ...fields }, (field) => `tailscale.${field}`),
                        );
                    }),
                    { discard: true },
                ).pipe(Effect.annotateLogs({ 'webhook.sender': 'tailscale', 'webhook.id': id, 'webhook.attempt': attempts }), Effect.withSpan('tailscale delivery')),
            { idle: '5 seconds' },
        );
        yield* schedules.drain(drain);
        return Tailscale.layerReceiver({ path, secrets: [secret], handle: ({ id, event }) => queue.offer(event, { id }).pipe(Effect.andThen(WebHost.use(({ waitUntil }) => waitUntil(drain)))) });
    }).pipe(Layer.unwrap, Layer.provide(QUEUE)),
);
