import { TailscaleEvent } from '@rasm/webhooks/tailscale';
import { Array, Config, Effect, Record, type Redacted, Schema, String } from 'effect';
import { HttpRouter } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const tailscaleLog = TailscaleEvent.matchOrElse({ KeyExpiry: () => Effect.logWarning, Policy: () => Effect.logWarning }, () => Effect.logInfo);
const logTailscale = Effect.fnUntraced(
    function* (name: string, id: string, events: typeof TailscaleEvent.Batch.Type) {
        const prefix = (field: string) => `${name}.${field}`;
        const encoded = yield* Effect.orDie(Schema.encodeEffect(TailscaleEvent.Batch)(events));
        yield* Effect.forEach(Array.zip(events, encoded), ([event, { data, ...fields }]) => Effect.annotateLogs(tailscaleLog(event)('Webhook event'), { 'webhook.sender': name, 'webhook.id': id, ...Record.mapKeys<string, unknown, string>({ ...fields, ...data }, prefix) }), { discard: true });
    },
    (effect, name) => Effect.withSpan(effect, `${name} delivery`),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const senders = {
    tailscale: Effect.fnUntraced(function* (name: string, secret: Redacted.Redacted) {
        const webhook = yield* TailscaleEvent.webhook([secret]);
        const enqueue = yield* webhook.queue({ name }, ({ id, event }) => logTailscale(name, id, event));
        return HttpRouter.route('POST', `/${name}`, webhook.receive(enqueue));
    }),
} as const;
const routes = HttpRouter.addAll(Effect.forEach(Record.toEntries(senders), ([name, sender]) => Effect.flatMap(Config.Redacted(`${String.toUpperCase(name)}_WEBHOOK_SECRET`), (secret) => sender(name, secret))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { routes };
