import { assert, it } from '@effect/vitest';
import { Presigned } from '@rasm/object-storage/presigned';
import { S3 } from '@rasm/object-storage/providers/s3';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { ByteSize, Duration, Effect, Option, Record, Redacted } from 'effect';
import { HttpServerRequest } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BASE_CONFIG = {
    bucket: 'rasm-media',
    endpoint: 'https://internal.s3.test/base',
    publicEndpoint: Option.none<string>(),
    region: 'eu-west-1',
    accessKeyId: Redacted.make('AKIATESTKEY'),
    secretAccessKey: Redacted.make('wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY'),
    sessionToken: Option.none<Redacted.Redacted<string>>(),
} as const;

const { GetObject, PutObject, CreateMultipartUpload, UploadPart, CompleteMultipartUpload, ListParts, AbortMultipartUpload } = Presigned.Request.cases;

const REQUEST_CASES = [
    {
        label: 'GetObject',
        request: GetObject.make({ key: 'photos/hero.jpg' }),
        options: { expiresIn: Duration.minutes(5) },
        expectedQuery: { 'X-Amz-Expires': '300' },
        expectedHeaders: {},
        expectedSignedHeaders: ['host'],
    },
    {
        label: 'PutObject with size and contentType',
        request: PutObject.make({ key: 'photos/hero.jpg' }),
        options: { expiresIn: Duration.minutes(10), contentType: 'image/jpeg', size: ByteSize.bytes(4096) },
        expectedQuery: { 'X-Amz-Expires': '600' },
        expectedHeaders: { 'Content-Type': 'image/jpeg', 'If-None-Match': '*' },
        expectedSignedHeaders: ['content-length', 'content-type', 'host', 'if-none-match'],
    },
    {
        label: 'PutObject without optional headers',
        request: PutObject.make({ key: 'photos/hero.jpg' }),
        options: {},
        expectedQuery: { 'X-Amz-Expires': '900' },
        expectedHeaders: { 'If-None-Match': '*' },
        expectedSignedHeaders: ['host', 'if-none-match'],
    },
    {
        label: 'CreateMultipartUpload',
        request: CreateMultipartUpload.make({ key: 'videos/reel.mp4' }),
        options: { contentType: 'video/mp4' },
        expectedQuery: { uploads: '', 'X-Amz-Expires': '900' },
        expectedHeaders: { 'Content-Type': 'video/mp4' },
        expectedSignedHeaders: ['content-type', 'host'],
    },
    {
        label: 'UploadPart',
        request: UploadPart.make({ key: 'videos/reel.mp4', uploadId: 'up-7', partNumber: 3 }),
        options: {},
        expectedQuery: { uploadId: 'up-7', partNumber: '3', 'X-Amz-Expires': '900' },
        expectedHeaders: {},
        expectedSignedHeaders: ['host'],
    },
    {
        label: 'CompleteMultipartUpload',
        request: CompleteMultipartUpload.make({ key: 'videos/reel.mp4', uploadId: 'up-7' }),
        options: {},
        expectedQuery: { uploadId: 'up-7', 'X-Amz-Expires': '900' },
        expectedHeaders: { 'If-None-Match': '*' },
        expectedSignedHeaders: ['host', 'if-none-match'],
    },
    {
        label: 'ListParts without marker',
        request: ListParts.make({ key: 'videos/reel.mp4', uploadId: 'up-7' }),
        options: {},
        expectedQuery: { uploadId: 'up-7', 'X-Amz-Expires': '900' },
        expectedHeaders: {},
        expectedSignedHeaders: ['host'],
    },
    {
        label: 'ListParts with partNumberMarker',
        request: ListParts.make({ key: 'videos/reel.mp4', uploadId: 'up-7', partNumberMarker: 12 }),
        options: {},
        expectedQuery: { uploadId: 'up-7', 'part-number-marker': '12', 'X-Amz-Expires': '900' },
        expectedHeaders: {},
        expectedSignedHeaders: ['host'],
    },
    {
        label: 'AbortMultipartUpload',
        request: AbortMultipartUpload.make({ key: 'videos/reel.mp4', uploadId: 'up-7' }),
        options: {},
        expectedQuery: { uploadId: 'up-7', 'X-Amz-Expires': '900' },
        expectedHeaders: {},
        expectedSignedHeaders: ['host'],
    },
] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each(REQUEST_CASES)(
    'signs $label with SigV4 query parameters and exact headers',
    Effect.fnUntraced(function* ({ request, options, expectedQuery, expectedHeaders, expectedSignedHeaders }) {
        const signed = yield* ObjectStorage.use((storage) => storage.sign(request, options)).pipe(Effect.provide(S3.layer(BASE_CONFIG)));
        const parsed = new URL(signed.url);

        assert.strictEqual(parsed.origin, 'https://internal.s3.test');
        assert.strictEqual(parsed.pathname, `/base/rasm-media/${request.key}`);
        const { 'X-Amz-Date': date = '', 'X-Amz-Signature': signature = '', ...query } = Record.fromEntries(parsed.searchParams.entries());
        assert.match(date, /^\d{8}T\d{6}Z$/u);
        assert.match(signature, /^[0-9a-f]{64}$/u);
        assert.deepStrictEqual(signed.headers, expectedHeaders);
        assert.deepStrictEqual(query, {
            ...expectedQuery,
            'X-Amz-Algorithm': 'AWS4-HMAC-SHA256',
            'X-Amz-Credential': `AKIATESTKEY/${date.slice(0, 8)}/eu-west-1/s3/aws4_request`,
            'X-Amz-SignedHeaders': expectedSignedHeaders.join(';'),
        });
    }),
);

it.effect(
    'percent-encodes RFC 3986 sub-delimiters and spaces while preserving path slashes',
    Effect.fnUntraced(function* () {
        const specialKey = "dir/a!b'c(d)e*f g+h%i.txt";
        const signed = yield* ObjectStorage.use((storage) => storage.sign(GetObject.make({ key: specialKey }))).pipe(Effect.provide(S3.layer(BASE_CONFIG)));
        const parsed = new URL(signed.url);

        assert.strictEqual(parsed.pathname, '/base/rasm-media/dir/a%21b%27c%28d%29e%2Af%20g%2Bh%25i.txt');
    }),
);

it.effect(
    'absolute public endpoint overrides internal origin and scoped session token appears in the signed query',
    Effect.fnUntraced(function* () {
        const absoluteLayer = S3.layer({
            ...BASE_CONFIG,
            publicEndpoint: Option.some('https://cdn.public.test/s3/'),
            sessionToken: Option.some(Redacted.make('session-tok-99')),
        });
        const absolute = yield* ObjectStorage.use((storage) => storage.sign(GetObject.make({ key: 'a.bin' }))).pipe(Effect.provide(absoluteLayer));
        const absoluteUrl = new URL(absolute.url);

        assert.strictEqual(absoluteUrl.origin, 'https://cdn.public.test');
        assert.strictEqual(absoluteUrl.pathname, '/s3/rasm-media/a.bin');
        assert.strictEqual(absoluteUrl.searchParams.get('X-Amz-Security-Token'), 'session-tok-99');
    }),
);

it.effect(
    'resolves relative public endpoint against request origin and refuses missing request context',
    Effect.fnUntraced(function* () {
        const relativeLayer = S3.layer({ ...BASE_CONFIG, publicEndpoint: Option.some('/storage-proxy') });
        const relative = yield* ObjectStorage.use((storage) => storage.sign(GetObject.make({ key: 'a.bin' }))).pipe(
            Effect.provide(relativeLayer),
            Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request('https://app.public.test/upload', { headers: { host: 'app.public.test' } }))),
        );
        const relativeUrl = new URL(relative.url);
        assert.strictEqual(relativeUrl.origin, 'https://app.public.test');
        assert.strictEqual(relativeUrl.pathname, '/storage-proxy/rasm-media/a.bin');

        const missingBase = yield* ObjectStorage.use((storage) => storage.endpoint).pipe(Effect.provide(relativeLayer), Effect.flip);
        assert.strictEqual(missingBase.reason._tag, 'Unavailable');
        assert.strictEqual(missingBase.operation, 'endpoint');
    }),
);
