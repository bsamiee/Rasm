import { assert, it } from '@effect/vitest';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { DateTime, Effect, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const encoder = new TextEncoder();
const payload = Schema.Struct({ at: Schema.DateTimeUtcFromString, attempts: Schema.Int });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { contentType: 'application/json; charset=utf-8', received: '\uFEFF{"at":"2024-03-01T09:08:07Z", "attempts":2}', written: '{"at":"2024-03-01T09:08:07.000Z","attempts":2}' },
    { contentType: 'application/x-www-form-urlencoded', received: 'at=2024-03-01T09%3A08%3A07Z&attempts=2', written: 'at=2024-03-01T09%3A08%3A07.000Z&attempts=2' },
])(
    'reads one typed event from $contentType and writes it back',
    Effect.fnUntraced(function* ({ contentType, received, written }) {
        const codec = Endpoint.make({ scheme: Scheme.standard, payload, contentType }).codec();
        const event = yield* Schema.decodeEffect(codec)(encoder.encode(received));
        assert.deepStrictEqual(event, { at: DateTime.makeUnsafe('2024-03-01T09:08:07Z'), attempts: 2 });
        assert.deepStrictEqual(yield* Schema.encodeEffect(codec)(event), encoder.encode(written));
    }),
);

it('refuses a media type it could never match', () => {
    assert.throws(() => {
        Endpoint.make({ scheme: Scheme.standard, payload, contentType: 'json' });
    }, /json/v);
});

it.effect(
    'refuses a string holding a byte that is no UTF-8',
    Effect.fnUntraced(function* () {
        const codec = Endpoint.make({ scheme: Scheme.standard, payload: Schema.String }).codec();
        const failure = yield* Effect.flip(Schema.decodeEffect(codec)(Uint8Array.of(0x22, 0xff, 0x22)));
        assert.include(failure.message, 'byte sequence');
    }),
);
