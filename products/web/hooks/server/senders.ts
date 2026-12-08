import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Receiver } from '@rasm/webhooks/receiver';
import { Config, Effect, Record, Schema } from 'effect';
import { PersistedQueue } from 'effect/persistence';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeTailscaleEvent = Schema.encodeEffect(Tailscale.payload.value);
const isTailscaleWarning = Tailscale.payload.value.isAnyOf(['KeyExpiry', 'Policy', 'Misconfiguration']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const routes = Receiver.router([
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
            .pipe(Effect.catchCause(Effect.logWarning), Effect.forever, Effect.forkScoped);
        return yield* Receiver.mount(Tailscale, {
            path: '/tailscale',
            secrets: Config.all([Config.Redacted('TAILSCALE_WEBHOOK_SECRET')]),
            handle: ({ id, event }) => queue.offer(event, { id }),
        });
    }),
]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { routes };
