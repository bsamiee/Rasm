import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Receiver } from '@rasm/webhooks/receiver';
import { Array, Config, Effect, Function, Record, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeTailscale = Schema.encodeEffect(Tailscale.Batch);
const isTailscaleWarning = Tailscale.Event.isAnyOf(['KeyExpiry', 'Policy']);
const logTailscale = ({ id, event: events }: { readonly id: string; readonly event: typeof Tailscale.Batch.Type }) =>
    encodeTailscale(events).pipe(
        Effect.orDie,
        Effect.map(
            Array.zipWith(events, ({ data, ...fields }, event) =>
                Effect.annotateLogs(
                    (isTailscaleWarning(event) ? Effect.logWarning : Effect.logInfo)('Webhook event'),
                    Record.mapKeys<string, unknown, string>({ ...fields, ...data }, (field) => `tailscale.${field}`),
                ),
            ),
        ),
        Effect.flatMap(Effect.forEach(Function.identity, { discard: true })),
        Effect.annotateLogs({ 'webhook.sender': 'tailscale', 'webhook.id': id }),
        Effect.withSpan('tailscale delivery'),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const routes = Receiver.router([
    Receiver.mount(Tailscale.endpoint, {
        path: '/tailscale',
        secrets: Config.map(Config.Redacted('TAILSCALE_WEBHOOK_SECRET'), Array.of),
        queue: { name: 'tailscale' },
        handle: logTailscale,
    }),
]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { routes };
