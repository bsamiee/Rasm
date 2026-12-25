import { assert, it } from '@effect/vitest';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { S3 } from '@rasm/object-storage/providers/s3';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Duration, Effect, Redacted } from 'effect';
import { HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const sign = (options?: Parameters<ObjectStorage['Service']['sign']>[1], key = 'a/b.bin') => ObjectStorage.use((storage) => storage.sign(PresignedUrl.Request.cases.GetObject.make({ key }), options)).pipe(Effect.map(({ url }) => new URL(url)));

// --- [FIXTURES] ------------------------------------------------------------------------

const CONFIG = { bucket: 'media', region: 'eu-west-1', credentials: { accessKeyId: Redacted.make('access'), secretAccessKey: Redacted.make('secret'), sessionToken: undefined } };
const INTERNAL = { ...CONFIG, endpoint: 'https://internal.s3.test/base' };

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'signs the presigned GET of the Signature Version 4 documentation to its published signature',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(Date.UTC(2013, 4, 24));
        const example = { bucket: 'examplebucket', region: 'us-east-1', endpoint: 'https://s3.amazonaws.com', forcePathStyle: false, credentials: { accessKeyId: Redacted.make('AKIAIOSFODNN7EXAMPLE'), secretAccessKey: Redacted.make('wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY'), sessionToken: undefined } };
        const { origin, pathname, searchParams } = yield* sign({ expiresIn: Duration.days(1) }, 'test.txt').pipe(Effect.provide(S3.layer(example)));
        assert.deepStrictEqual([`${origin}${pathname}`, searchParams.get('X-Amz-Signature')], ['https://examplebucket.s3.amazonaws.com/test.txt', 'aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404']);
    }),
);

it.effect.each([
    { name: 'the host AWS gives a bucket when no endpoint is named', config: CONFIG, expected: 'https://media.s3.eu-west-1.amazonaws.com/a/b.bin' },
    { name: 'the internal endpoint when no other is public', config: INTERNAL, expected: 'https://internal.s3.test/base/media/a/b.bin' },
    { name: 'a bucket host of an endpoint told to use them', config: { ...INTERNAL, forcePathStyle: false }, expected: 'https://media.internal.s3.test/base/a/b.bin' },
    { name: 'an absolute public endpoint', config: { ...INTERNAL, publicEndpoint: 'https://cdn.public.test/s3/' }, expected: 'https://cdn.public.test/s3/media/a/b.bin' },
    { name: 'a relative public endpoint under the origin of the request', config: { ...INTERNAL, publicEndpoint: '/storage-proxy' }, expected: 'https://app.public.test/storage-proxy/media/a/b.bin' },
])(
    'signs for $name',
    Effect.fnUntraced(function* ({ config, expected }) {
        const request = HttpServerRequest.fromWeb(new Request('https://app.public.test/upload', { headers: { host: 'app.public.test' } }));
        const { origin, pathname } = yield* sign().pipe(Effect.provide(S3.layer(config)), Effect.provideService(HttpServerRequest.HttpServerRequest, request));
        assert.strictEqual(`${origin}${pathname}`, expected);
    }),
);

it.effect.each([
    { key: '/lead', path: '/base/media//lead' },
    { key: 'a//b', path: '/base/media/a//b' },
    { key: "p/a!b'c(d)*.txt", path: '/base/media/p/a%21b%27c%28d%29%2A.txt' },
])(
    'signs the path $path for key $key, which the server reads back to that key',
    Effect.fnUntraced(function* ({ key, path }) {
        assert.strictEqual((yield* sign({}, key).pipe(Effect.provide(S3.layer(INTERNAL)))).pathname, path);
    }),
);

it.effect(
    'refuses a relative public endpoint outside a request',
    Effect.fnUntraced(function* () {
        const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.endpoint)).pipe(Effect.provide(S3.layer({ ...INTERNAL, publicEndpoint: '/storage-proxy' })));
        assert.deepStrictEqual([error.operation, error.reason._tag], ['endpoint', 'Unavailable']);
    }),
);

it.effect(
    'carries the session token of temporary credentials in the signed query',
    Effect.fnUntraced(function* () {
        const { searchParams } = yield* sign().pipe(Effect.provide(S3.layer({ ...INTERNAL, credentials: { ...CONFIG.credentials, sessionToken: Redacted.make('session+token/99==') } })));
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
        const { searchParams } = yield* sign({ expiresIn }).pipe(Effect.provide(S3.layer(INTERNAL)));
        assert.strictEqual(searchParams.get('X-Amz-Expires'), expected);
    }),
);

it.effect.each([{ expiresIn: Duration.sum(Duration.days(7), Duration.seconds(1)) }, { expiresIn: Duration.infinity }])(
    'refuses $expiresIn, past the seven days a Signature Version 4 query lasts',
    Effect.fnUntraced(function* ({ expiresIn }) {
        const error = yield* Effect.flip(sign({ expiresIn })).pipe(Effect.provide(S3.layer(INTERNAL)));
        assert.strictEqual(error.reason._tag, 'ExpiryOutOfRange');
    }),
);
