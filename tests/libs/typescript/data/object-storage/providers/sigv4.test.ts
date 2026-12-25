import { assert, it } from '@effect/vitest';
import { Presigned } from '@rasm/object-storage/presigned';
import { S3 } from '@rasm/object-storage/providers/s3';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Duration, Effect, Option, Redacted } from 'effect';
import { HttpServerRequest } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const sign = (options?: Parameters<ObjectStorage['Service']['sign']>[1]) => ObjectStorage.use((storage) => storage.sign(Presigned.Request.cases.GetObject.make({ key: 'a/b.bin' }), options)).pipe(Effect.map(({ url }) => new URL(url)));

// --- [FIXTURES] ------------------------------------------------------------------------

const CONFIG = { bucket: 'media', endpoint: 'https://internal.s3.test/base', publicEndpoint: Option.none(), region: 'eu-west-1', accessKeyId: Redacted.make('access'), secretAccessKey: Redacted.make('secret'), sessionToken: Option.none() };

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { name: 'the internal endpoint when no other is public', publicEndpoint: Option.none(), expected: 'https://internal.s3.test/base/media/a/b.bin' },
    { name: 'an absolute public endpoint', publicEndpoint: Option.some('https://cdn.public.test/s3/'), expected: 'https://cdn.public.test/s3/media/a/b.bin' },
    { name: 'a relative public endpoint under the origin of the request', publicEndpoint: Option.some('/storage-proxy'), expected: 'https://app.public.test/storage-proxy/media/a/b.bin' },
])(
    'signs for $name',
    Effect.fnUntraced(function* ({ publicEndpoint, expected }) {
        const request = HttpServerRequest.fromWeb(new Request('https://app.public.test/upload', { headers: { host: 'app.public.test' } }));
        const { origin, pathname } = yield* sign().pipe(Effect.provide(S3.layer({ ...CONFIG, publicEndpoint })), Effect.provideService(HttpServerRequest.HttpServerRequest, request));
        assert.strictEqual(`${origin}${pathname}`, expected);
    }),
);

it.effect(
    'refuses a relative public endpoint outside a request',
    Effect.fnUntraced(function* () {
        const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.endpoint)).pipe(Effect.provide(S3.layer({ ...CONFIG, publicEndpoint: Option.some('/storage-proxy') })));
        assert.deepStrictEqual([error.operation, error.reason._tag], ['endpoint', 'Unavailable']);
    }),
);

it.effect(
    'carries the session token of temporary credentials in the signed query',
    Effect.fnUntraced(function* () {
        const { searchParams } = yield* sign().pipe(Effect.provide(S3.layer({ ...CONFIG, sessionToken: Option.some(Redacted.make('session+token/99==')) })));
        assert.strictEqual(searchParams.get('X-Amz-Security-Token'), 'session+token/99==');
    }),
);

it.effect.each([
    { expiresIn: Duration.zero, expected: '1' },
    { expiresIn: Duration.millis(2999), expected: '2' },
    { expiresIn: Duration.days(7), expected: '604800' },
])(
    'signs a request of $expiresIn for $expected whole seconds',
    Effect.fnUntraced(function* ({ expiresIn, expected }) {
        const { searchParams } = yield* sign({ expiresIn }).pipe(Effect.provide(S3.layer(CONFIG)));
        assert.strictEqual(searchParams.get('X-Amz-Expires'), expected);
    }),
);

it.effect.each([{ expiresIn: Duration.sum(Duration.days(7), Duration.seconds(1)) }, { expiresIn: Duration.infinity }])(
    'refuses $expiresIn, past the seven days a Signature Version 4 query lasts',
    Effect.fnUntraced(function* ({ expiresIn }) {
        const error = yield* Effect.flip(sign({ expiresIn })).pipe(Effect.provide(S3.layer(CONFIG)));
        assert.strictEqual(error.reason._tag, 'ExpiryOutOfRange');
    }),
);

it.effect.each(['a/../../other/x', 'a/./b'])(
    'refuses to sign key %s, which a URL resolves to another object',
    Effect.fnUntraced(function* (key) {
        const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.sign(Presigned.Request.cases.GetObject.make({ key })))).pipe(Effect.provide(S3.layer(CONFIG)));
        assert.deepStrictEqual([error.operation, error.reason._tag, error.key], ['sign', 'InvalidKey', Option.some(key)]);
    }),
);

it.effect.each([
    { key: '/lead', expected: '/base/media//lead' },
    { key: 'a//b', expected: '/base/media/a//b' },
    { key: "p/a!b'c(d)*.txt", expected: '/base/media/p/a%21b%27c%28d%29%2A.txt' },
])(
    'signs key $key at $expected',
    Effect.fnUntraced(function* ({ key, expected }) {
        const { url } = yield* ObjectStorage.use((storage) => storage.sign(Presigned.Request.cases.GetObject.make({ key }))).pipe(Effect.provide(S3.layer(CONFIG)));
        assert.strictEqual(new URL(url).pathname, expected);
    }),
);
