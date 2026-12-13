import { CreateBucketCommand, S3Client } from '@aws-sdk/client-s3';
import { assert, layer } from '@effect/vitest';
import { Presigned } from '@rasm/object-storage/presigned';
import { S3 } from '@rasm/object-storage/providers/s3';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { containers } from '@rasm/testing/containers';
import { ByteSize, ConfigProvider, Effect, Layer, Option, Record, Schema, Struct } from 'effect';
import { FetchHttpClient, Headers, HttpClient, HttpClientRequest } from 'effect/http';
import { GenericContainer, Wait } from 'testcontainers';

// --- [CONSTANTS] -----------------------------------------------------------------------

const credentials = { accessKeyId: 'storage-access', secretAccessKey: 'storage-secret' } as const;
const bucket = 'objects';
const region = 'us-east-1';
const port = 9000;
const mime = 'video/mp4';
const encoder = new TextEncoder();
const uploaded = /<UploadId>(?<id>[^<]+)<\/UploadId>/u;
const listed = /<PartNumber>(?<part>\d+)<\/PartNumber>/gu;
const failure = /<Code>(?<code>[^<]+)<\/Code>/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const body = (size: number) => Uint8Array.from({ length: size }, (_, index) => (index * 31) % 253);
const sent = Effect.fnUntraced(function* (request: typeof Presigned.UploadRequest.Encoded, size: number, bytes?: Uint8Array) {
    const decoded = yield* Schema.decodeEffect(Presigned.UploadRequest)(request);
    const { url, headers } = yield* ObjectStorage.use(({ sign }) => sign(decoded, { size: ByteSize.bytes(size), contentType: mime }));
    const made = HttpClientRequest.make(request.method)(url, { headers });
    const response = yield* HttpClient.execute(bytes === undefined ? made : HttpClientRequest.bodyUint8Array(made, bytes, Option.getOrUndefined(Headers.get(Headers.fromInput(headers), 'content-type'))));
    const text = yield* response.text;
    return { status: response.status, code: Option.fromNullishOr(failure.exec(text)?.groups?.['code']), etag: Headers.get(response.headers, 'etag'), text };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const served = Layer.unwrap(
    Effect.gen(function* () {
        const container = yield* Effect.acquireDisposable(
            Effect.promise(() =>
                new GenericContainer(containers.rustfs)
                    .withEnvironment({ RUSTFS_ACCESS_KEY: credentials.accessKeyId, RUSTFS_SECRET_KEY: credentials.secretAccessKey, RUSTFS_CONSOLE_ENABLE: 'false' })
                    .withTmpFs(Struct.Record(['/data', '/logs'], 'rw,uid=10001,gid=10001,mode=0700'))
                    .withExposedPorts(port)
                    .withWaitStrategy(Wait.forHttp('/health/ready', port))
                    .start(),
            ),
        );
        const endpoint = `http://${container.getHost()}:${container.getMappedPort(port)}`;
        const client = yield* Effect.acquireRelease(
            Effect.sync(() => new S3Client({ endpoint, region, credentials, forcePathStyle: true })),
            (opened) => Effect.sync(() => opened.destroy()),
        );
        yield* Effect.promise(() => client.send(new CreateBucketCommand({ Bucket: bucket })));
        return Layer.merge(S3.env(bucket).pipe(Layer.provide(ConfigProvider.layer(ConfigProvider.fromUnknown({ AWS_ENDPOINT_URL_S3: endpoint, AWS_REGION: region, AWS_ACCESS_KEY_ID: credentials.accessKeyId, AWS_SECRET_ACCESS_KEY: credentials.secretAccessKey })))), FetchHttpClient.layer);
    }),
);

layer(served, { excludeTestServices: true })('presigned requests to S3', (it) => {
    it.effect(
        'stores the body of a presigned upload sent with its stated headers, and refuses a second upload to its key and a body of another size',
        Effect.fnUntraced(function* () {
            const first = { method: 'PUT', key: 'media/first.mp4' } as const;
            const second = { method: 'PUT', key: 'media/second.mp4' } as const;
            const bytes = body(21);
            const outcomes = {
                accepted: yield* sent(first, bytes.byteLength, bytes),
                repeated: yield* sent(first, bytes.byteLength, bytes.toReversed()),
                resized: yield* sent(second, bytes.byteLength, body(22)),
            };
            const storage = yield* ObjectStorage;
            const firstObject = yield* storage.get(first.key);
            assert.deepStrictEqual(
                { ...Record.map(outcomes, ({ status, code }) => [status, code]), first: [firstObject.info.contentType, yield* firstObject.bytes], second: yield* storage.head(second.key) },
                { accepted: [200, Option.none()], repeated: [412, Option.some('PreconditionFailed')], resized: [403, Option.some('SignatureDoesNotMatch')], first: [mime, bytes], second: Option.none() },
            );
        }),
    );

    it.effect(
        'assembles an object from presigned create, part, list, and complete requests',
        Effect.fnUntraced(function* () {
            const key = 'media/parted.mp4';
            const uploadId = yield* Effect.fromNullishOr(uploaded.exec((yield* sent({ method: 'POST', key }, 0)).text)?.groups?.['id']);
            const bytes = body(34);
            const etag = yield* Effect.fromOption((yield* sent({ method: 'PUT', key, uploadId, partNumber: 1 }, bytes.byteLength, bytes)).etag);
            const parts = yield* sent({ method: 'GET', key, uploadId }, 0);
            const completed = yield* sent({ method: 'POST', key, uploadId }, 0, encoder.encode(`<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>${etag}</ETag></Part></CompleteMultipartUpload>`));
            const object = yield* ObjectStorage.use((storage) => storage.get(key));
            assert.deepStrictEqual({ listed: Array.from(parts.text.matchAll(listed), (match) => match.groups?.['part']), completed: [completed.status, completed.code], assembled: [object.info.contentType, yield* object.bytes] }, { listed: ['1'], completed: [200, Option.none()], assembled: [mime, bytes] });
        }),
    );

    it.effect(
        'removes a multipart upload with the parts it holds',
        Effect.fnUntraced(function* () {
            const key = 'media/abandoned.mp4';
            const uploadId = yield* Effect.fromNullishOr(uploaded.exec((yield* sent({ method: 'POST', key }, 0)).text)?.groups?.['id']);
            yield* sent({ method: 'PUT', key, uploadId, partNumber: 1 }, 5, body(5));
            const held = yield* sent({ method: 'GET', key, uploadId }, 0);
            yield* ObjectStorage.use((storage) => storage.abortUpload(key, uploadId).pipe(Effect.andThen(storage.delete(key))));
            const gone = yield* sent({ method: 'GET', key, uploadId }, 0);
            assert.deepStrictEqual({ held: Array.from(held.text.matchAll(listed), (match) => match.groups?.['part']), gone: [gone.status, gone.code], stored: yield* ObjectStorage.use((storage) => storage.head(key)) }, { held: ['1'], gone: [404, Option.some('NoSuchUpload')], stored: Option.none() });
        }),
    );
});
