import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Doppler } from '@rasm/webhooks/providers/doppler';
import { Receiver } from '@rasm/webhooks/receiver';
import { DateTime, Effect, Redacted, SchemaIssue } from 'effect';
import { HttpClientRequest, HttpServerRequest } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const timestamp = DateTime.makeUnsafe('2023-11-14T22:13:20.000Z');
const wire =
    '{"type":"config.secrets.update","config":{"name":"prd","root":true,"locked":false,"initial_fetch_at":null,"last_fetch_at":"2023-11-14T22:13:20.000Z","created_at":"2023-11-14T22:13:20.000Z","environment":"prd","project":"app","slug":"slug"},"project":{"id":"app","slug":"app","name":"App","description":null,"created_at":"2023-11-14T22:13:20.000Z"},"workplace":{"id":"wp_1","name":"Workspace"},"diff":{"added":["NEW_KEY"],"removed":["OLD_KEY"],"updated":["API_URL"]}}';

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'accepts a secrets update under its signature (independent Python hmac) and keeps the diff',
    Effect.fnUntraced(function* () {
        const receiver = yield* Receiver.make({ endpoint: Doppler, secrets: [Redacted.make('doppler-secret')] });
        const request = HttpClientRequest.post('https://hooks.test/doppler', { headers: { 'x-doppler-signature': 'sha256=d90ae88c7466d76373b61476996a6b1c9eafbe2c541b8a7d8eb25061bd59e419' } }).pipe(HttpClientRequest.bodyText(wire, 'application/json'));
        const { event } = yield* receiver.verify(HttpServerRequest.fromClientRequest(request));
        assertSome(Doppler.eventTypeOf(event), 'config.secrets.update');
        assert.deepStrictEqual(event, {
            type: 'config.secrets.update',
            config: { name: 'prd', root: true, locked: false, initial_fetch_at: null, last_fetch_at: timestamp, created_at: timestamp, environment: 'prd', project: 'app', slug: 'slug' },
            project: { id: 'app', slug: 'app', name: 'App', description: null, created_at: timestamp },
            workplace: { id: 'wp_1', name: 'Workspace' },
            diff: { added: ['NEW_KEY'], removed: ['OLD_KEY'], updated: ['API_URL'] },
        });
    }, Effect.provide(layer)),
);

it.effect(
    'refuses another event type at its type field',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(Doppler.decode(encoder.encode(wire.replace('config.secrets.update', 'config.deleted'))));
        assert.deepStrictEqual(
            formatIssue(failure.issue).issues.map(({ path }) => path),
            [['type']],
        );
    }),
);
