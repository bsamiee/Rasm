import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Receiver } from '@rasm/webhooks/receiver';
import { Config, Effect, Record, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeTailscaleEvent = Schema.encodeEffect(Tailscale.payload.value);
const isTailscaleWarning = Tailscale.payload.value.isAnyOf(['KeyExpiry', 'Policy', 'Misconfiguration']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const routes = Receiver.router([
    Receiver.mount(Tailscale, {
        path: '/tailscale',
        secrets: Config.all([Config.Redacted('TAILSCALE_WEBHOOK_SECRET')]),
        queue: { name: 'tailscale' },
        handle: ({ id, event: events }) =>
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
    }),
]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { routes };
