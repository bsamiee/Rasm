import { drainQueue } from '@rasm/web-hosting/drain-queue';
import { WebHost } from '@rasm/web-hosting/host';
import { serveApp } from '@rasm/web-hosting/serve';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Effect, Layer, Record, Schema } from 'effect';
import { PersistedQueue } from 'effect/persistence';
import hosting from '#/hosting.config';

// --- [VALUES] --------------------------------------------------------------------------

const PROVIDER = 'tailscale';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEvent = Schema.encodeEffect(Tailscale.payload.value);
const isWarning = Tailscale.payload.value.isAnyOf(['KeyExpiry', 'Policy', 'Misconfiguration']);

const recordEvent = Effect.fnUntraced(function* (event: typeof Tailscale.payload.value.Type) {
    const { data, ...fields } = yield* Effect.orDie(encodeEvent(event));
    const log = isWarning(event) ? Effect.logWarning : Effect.logInfo;
    yield* Effect.annotateLogs(
        log('Webhook event delivered'),
        Record.mapKeys<string, unknown, string>({ ...data, ...fields }, (field) => `${PROVIDER}.${field}`),
    );
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

export default serveApp(hosting, ({ QUEUE, TAILSCALE_WEBHOOK_SECRET: { path, secret } }, schedules) =>
    Effect.gen(function* () {
        const queue = yield* PersistedQueue.make({ name: PROVIDER, schema: Tailscale.payload });
        const drain = drainQueue(queue, (events, { id, attempts }) => Effect.forEach(events, recordEvent, { discard: true }).pipe(Effect.annotateLogs({ 'webhook.provider': PROVIDER, 'webhook.id': id, 'webhook.attempt': attempts }), Effect.withSpan(`${PROVIDER} delivery`)), { idle: '1 second' });
        yield* schedules.drain(drain);
        return Tailscale.layerReceiver({ path, secrets: [secret], handle: ({ id, event }) => queue.offer(event, { id }).pipe(Effect.andThen(WebHost.use(({ waitUntil }) => waitUntil(drain)))) });
    }).pipe(Layer.unwrap, Layer.provide(QUEUE)),
);
