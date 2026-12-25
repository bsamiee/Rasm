import { PutBucketCorsCommand, S3Client } from '@aws-sdk/client-s3';
import { assert, layer } from '@effect/vitest';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { S3 } from '@rasm/object-storage/providers/s3';
import { SignatureV4 } from '@rasm/object-storage/signature-v4';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { ByteSize, Config, Effect, Option, Redacted, Struct } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest } from 'effect/http';
import { rustfs } from '#/rustfs';
import { signingCases } from '#/signing-cases';
import { storageCases } from '#/storage-cases';

// --- [TYPES] ---------------------------------------------------------------------------

const { AbortMultipartUpload, CreateMultipartUpload, GetObject, ListParts, PutObject } = PresignedUrl.Request.cases;

// --- [VALUES] --------------------------------------------------------------------------

const settings = Config.all({ bucket: Config.NonEmptyString('BUCKET'), ...SignatureV4.environment });

// --- [OPERATIONS] ----------------------------------------------------------------------

const send = Effect.fnUntraced(function* (target: typeof PresignedUrl.Request.Type, body?: string, size?: number) {
    const { method, url, headers } = yield* ObjectStorage.use((storage) => storage.sign(target, { ...(size !== undefined && { size: ByteSize.bytes(size) }) }));
    const response = yield* HttpClient.execute(HttpClientRequest.make(method)(url).pipe(HttpClientRequest.setBody(body === undefined ? HttpBody.empty : HttpBody.text(body)), HttpClientRequest.setHeaders(headers)));
    return { status: response.status, body: yield* response.text };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(rustfs, { excludeTestServices: true })('S3', (it) => {
    storageCases(it, { deleteLimit: 1000 });

    signingCases(it);

    it.effect(
        'refuses a presigned upload of another size than it was signed for',
        Effect.fnUntraced(function* () {
            const target = PutObject.make({ key: 'presigned/resized.txt' });
            assert.strictEqual((yield* send(target, 'twelve bytes', 11)).status, 403);
            assert.deepStrictEqual(yield* ObjectStorage.use((storage) => storage.head(target.key)), Option.none());
        }),
    );

    it.effect(
        'lets a page of another origin send every header it signs, under the rules PresignedUrl states',
        Effect.fnUntraced(function* () {
            const { bucket, credentials, ...connection } = yield* settings;
            const { methods, headers, exposeHeaders } = PresignedUrl.cors;
            const client = yield* Effect.acquireRelease(
                Effect.sync(() => new S3Client({ ...connection, forcePathStyle: true, credentials: { accessKeyId: Redacted.value(credentials.accessKeyId), secretAccessKey: Redacted.value(credentials.secretAccessKey) } })),
                (opened) => Effect.sync(() => opened.destroy()),
            );
            yield* Effect.promise(() => client.send(new PutBucketCorsCommand({ Bucket: bucket, CORSConfiguration: { CORSRules: [{ AllowedOrigins: ['https://app.test'], AllowedMethods: [...methods], AllowedHeaders: headers, ExposeHeaders: exposeHeaders }] } })));
            const signed = yield* ObjectStorage.use((storage) => storage.sign(PutObject.make({ key: 'cors.txt' }), { contentType: 'text/plain', contentEncoding: 'gzip', contentLanguage: 'fa', contentDisposition: 'inline', cacheControl: 'no-cache' }));
            const names = Struct.keys(signed.headers);
            const preflight = yield* HttpClient.execute(HttpClientRequest.options(signed.url, { headers: { origin: 'https://app.test', 'access-control-request-method': signed.method, 'access-control-request-headers': names.join() } }));
            const allowed = (preflight.headers['access-control-allow-headers'] ?? '').toLowerCase().split(/, ?/v);
            assert.deepStrictEqual([names.length, names.filter((name) => !allowed.includes(name)), preflight.headers['access-control-allow-origin']], [6, [], 'https://app.test']);
        }),
    );

    it.effect(
        'holds the SHA-256 digest of an object sent in one request, and none of one sent in parts',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const whole = yield* storage.put('digested/whole.txt', 'hello world');
            const parts = yield* storage.put('digested/parts.bin', new Uint8Array(5 * 1024 * 1024 + 1));
            assert.deepStrictEqual([whole.digest, parts.digest], ['uU0nuZNNPgilLlLX2n2r+sSE7+N6U4DukIj3rOLvzek=', undefined]);
        }),
    );

    it.effect.each([
        { name: 'abortUpload', abort: (key: string, uploadId: string) => ObjectStorage.use((storage) => storage.abortUpload(key, uploadId)) },
        { name: 'a presigned abort', abort: (key: string, uploadId: string) => send(AbortMultipartUpload.make({ key, uploadId })) },
    ])(
        'drops an open multipart upload through $name, which repeats without error',
        Effect.fnUntraced(function* ({ abort }) {
            const key = 'presigned/abandoned.bin';
            const { body } = yield* send(CreateMultipartUpload.make({ key }));
            const uploadId = yield* Effect.fromNullishOr(/<UploadId>(?<id>[^<]+)<\/UploadId>/v.exec(body)?.groups?.['id']);
            const listing = ListParts.make({ key, uploadId });
            assert.strictEqual((yield* send(listing)).status, 200);
            yield* abort(key, uploadId);
            assert.strictEqual((yield* send(listing)).status, 404);
            yield* abort(key, uploadId);
        }),
    );

    it.effect(
        'reports a missing bucket as unavailable storage, and an object missing from one it has as not found',
        Effect.fnUntraced(function* () {
            const absent = ObjectStorage.use((storage) => Effect.flip(storage.get('absent')));
            const [bucket, object] = yield* Effect.all([absent.pipe(Effect.provide(S3.layerConfig(Config.map(settings, (held) => ({ ...held, bucket: 'absent-bucket' }))))), absent]);
            assert.deepStrictEqual([bucket.reason._tag, object.reason._tag], ['Unavailable', 'NotFound']);
        }),
    );

    it.effect(
        'reports a wrong secret as denied access',
        Effect.fnUntraced(function* () {
            const denied = S3.layerConfig(Config.map(settings, (held) => ({ ...held, credentials: { ...held.credentials, secretAccessKey: Redacted.make('another-secret') } })));
            const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.get('denied'))).pipe(Effect.provide(denied));
            assert.strictEqual(error.reason._tag, 'AccessDenied');
        }),
    );

    it.effect(
        'signs with the credentials its client resolves',
        Effect.fnUntraced(function* () {
            yield* ObjectStorage.use((storage) => storage.put('resolved.txt', 'held'));
            const resolving = S3.layerConfig(Config.map(settings, ({ credentials, ...held }) => ({ ...held, client: { credentials: () => Promise.resolve({ accessKeyId: Redacted.value(credentials.accessKeyId), secretAccessKey: Redacted.value(credentials.secretAccessKey) }) } })));
            assert.deepStrictEqual(yield* send(GetObject.make({ key: 'resolved.txt' })).pipe(Effect.provide(resolving)), { status: 200, body: 'held' });
        }),
    );
});
