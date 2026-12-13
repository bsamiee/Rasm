import { Mount } from '@rasm/web-hosting/mount';
import { serve } from '@rasm/web-hosting/server';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Receiver } from '@rasm/webhooks/receiver';
import { Duration, Effect, Layer, Option, Record, Schema } from 'effect';
import { PersistedQueue } from 'effect/persistence';
import hosting from '#/hosting.config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const IDLE = Duration.seconds(5);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeTailscaleEvent = Schema.encodeEffect(Tailscale.payload.value);
const isTailscaleWarning = Tailscale.payload.value.isAnyOf(['KeyExpiry', 'Policy', 'Misconfiguration']);

// --- [COMPOSITION] ---------------------------------------------------------------------

export default serve(hosting, ({ QUEUE, TAILSCALE_WEBHOOK_SECRET }) =>
    Receiver.layerRouter([
        Effect.gen(function* () {
            const queue = yield* PersistedQueue.make({ name: 'tailscale', schema: Tailscale.payload });
            const drain = queue
                .take((events, { id, attempts }) =>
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
                )
                .pipe(Effect.timeoutOption(IDLE), Effect.repeat({ while: Option.isSome }));
            yield* Mount.schedule('drain', drain);
            return yield* Receiver.mount(Tailscale, {
                path: hosting.env.TAILSCALE_WEBHOOK_SECRET.path,
                secrets: [TAILSCALE_WEBHOOK_SECRET],
                handle: ({ id, event }) => queue.offer(event, { id }).pipe(Effect.andThen(Mount.use(({ waitUntil }) => waitUntil(drain)))),
            });
        }),
    ]).pipe(Layer.provide(QUEUE)),
);
