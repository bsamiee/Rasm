import { hash } from 'node:crypto';
import { assert, it, layer } from '@effect/vitest';
import { assertNone, assertTrue } from '@effect/vitest/utils';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { uploadObject } from '@rasm/object-storage/upload-object';
import { Array, ByteSize, Effect, Number, Option, Ref, Schedule, Stream } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { rustfs } from '#/rustfs';

// --- [VALUES] --------------------------------------------------------------------------

const MIB = 1024 * 1024;

// --- [OPERATIONS] ----------------------------------------------------------------------

const upload = (options: Omit<Parameters<typeof uploadObject>[0], 'sign'>) => Stream.unwrap(ObjectStorage.useSync(({ sign }) => uploadObject({ retry: Schedule.recurs(0), sign, ...options })));
const interruptUpload = (options: Omit<Parameters<typeof uploadObject>[0], 'sign'>) =>
    ObjectStorage.use(({ sign }) =>
        uploadObject({
            retry: Schedule.recurs(0),
            ...options,
            sign: (request) =>
                Effect.filterOrFail(
                    sign(request),
                    () => request._tag !== 'CompleteMultipartUpload',
                    () => request,
                ),
        }).pipe(Stream.runDrain, Effect.flip),
    ).pipe(
        Effect.map((failure) => {
            assertTrue(failure._tag === 'CompleteMultipartUpload');
            return failure.uploadId;
        }),
    );
const digest = (bytes: Uint8Array) => hash('sha256', bytes);
const storedDigest = (key: string) =>
    ObjectStorage.use((storage) => storage.get(key)).pipe(
        Effect.flatMap(({ bytes }) => bytes),
        Effect.map(digest),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const FILE = new Blob([new Uint8Array(5 * MIB).fill(31), new Uint8Array(5 * MIB).fill(67), new Uint8Array(MIB).fill(119)]);

// --- [TESTS] ---------------------------------------------------------------------------

layer(rustfs, { excludeTestServices: true })('uploadObject to S3', (suite) => {
    suite.effect.each([0, 5 * MIB])(
        'sends a file of %i bytes, no more than one part, in one request',
        Effect.fnUntraced(function* (size) {
            const key = `single/${size}`;
            const file = FILE.slice(0, size);
            const progress = yield* Stream.runCollect(upload({ key, file }));
            assert.deepStrictEqual(progress, [
                { uploaded: ByteSize.zero, uploadId: Option.none() },
                { uploaded: ByteSize.bytes(size), uploadId: Option.none() },
            ]);
            assert.strictEqual(yield* storedDigest(key), digest(yield* Effect.promise(() => file.bytes())));
        }),
    );

    suite.effect(
        'assembles parts uploaded side by side in file order, reporting each one under one upload',
        Effect.fnUntraced(function* () {
            const progress = yield* Stream.runCollect(upload({ key: 'parts', file: FILE, concurrency: 3 }));
            const uploaded = progress.map((step) => ByteSize.toNumberUnsafe(step.uploaded));
            assert.strictEqual(yield* storedDigest('parts'), digest(yield* Effect.promise(() => FILE.bytes())));
            assert.deepStrictEqual([uploaded.at(0), uploaded.at(-1)], [0, 11 * MIB]);
            assert.deepStrictEqual(Array.zipWith(uploaded, uploaded.slice(1), (before, after) => after - before).toSorted(Number.Order), [MIB, 5 * MIB, 5 * MIB]);
            assert.lengthOf(Array.dedupe(progress.map(({ uploadId }) => Option.getOrThrow(uploadId))), 1);
        }),
    );

    suite.effect(
        'resumes an upload, keeping the parts whose size still fits the file and sending the rest again',
        Effect.fnUntraced(function* () {
            const uploadId = yield* interruptUpload({ key: 'resumed', file: FILE.slice(0, 5 * MIB + 123), abortOnError: false });
            const progress = yield* Stream.runCollect(upload({ key: 'resumed', file: FILE, uploadId, concurrency: 1 }));
            assert.deepStrictEqual(
                progress.map(({ uploaded }) => ByteSize.toNumberUnsafe(uploaded)),
                [5 * MIB, 10 * MIB, 11 * MIB],
            );
            assert.strictEqual(yield* storedDigest('resumed'), digest(yield* Effect.promise(() => FILE.bytes())));
        }),
    );

    suite.effect.each([
        { name: 'drops a new upload that fails', options: {}, resumed: false, status: 404 },
        { name: 'keeps a new upload that fails when told to', options: { abortOnError: false }, resumed: false, status: 200 },
        { name: 'keeps a resumed upload that fails', options: {}, resumed: true, status: 200 },
        { name: 'drops a resumed upload that fails when told to', options: { abortOnError: true }, resumed: true, status: 404 },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ name, options, resumed, status }) {
            const opened = resumed ? { uploadId: yield* interruptUpload({ key: name, file: FILE, abortOnError: false }) } : {};
            const uploadId = yield* interruptUpload({ key: name, file: FILE, ...options, ...opened });
            const { url } = yield* ObjectStorage.use((storage) => storage.sign(PresignedUrl.Request.cases.ListParts.make({ key: name, uploadId })));
            assert.strictEqual((yield* HttpClient.get(url)).status, status);
        }),
    );

    suite.effect(
        'retries a request the server was too busy for',
        Effect.fnUntraced(function* () {
            const busy = yield* Ref.make(true);
            const client = HttpClient.transform(yield* HttpClient.HttpClient, (response, request) =>
                busy.pipe(
                    Ref.getAndSet(false),
                    Effect.flatMap((refused) => (refused ? Effect.succeed(HttpClientResponse.fromWeb(request, new Response(null, { status: 503 }))) : response)),
                ),
            );
            yield* Stream.runDrain(upload({ key: 'retried', file: new Blob(['held']), retry: Schedule.recurs(1) })).pipe(Effect.provideService(HttpClient.HttpClient, client));
            assert.strictEqual(yield* storedDigest('retried'), digest(new TextEncoder().encode('held')));
        }),
    );

    suite.effect(
        'fails when a part comes back without the ETag its completion needs',
        Effect.fnUntraced(function* () {
            const client = HttpClient.transform(yield* HttpClient.HttpClient, (response, request) => (request.method === 'PUT' ? Effect.map(response, ({ status }) => HttpClientResponse.fromWeb(request, new Response(null, { status }))) : response));
            const failure = yield* Stream.runDrain(upload({ key: 'untagged', file: FILE })).pipe(Effect.provideService(HttpClient.HttpClient, client), Effect.flip);
            assertTrue(failure._tag === 'ObjectStorageError');
            assert.deepStrictEqual([failure.subject, failure.reason._tag, failure.key], ['put', 'Unavailable', 'untagged']);
            assertNone(yield* ObjectStorage.use((storage) => storage.head('untagged')));
        }),
    );
});

it.effect.each([
    { name: 'without an upload ID', body: '<InitiateMultipartUploadResult><Bucket>objects</Bucket></InitiateMultipartUploadResult>' },
    { name: 'with an empty upload ID', body: '<InitiateMultipartUploadResult><UploadId/></InitiateMultipartUploadResult>' },
    { name: 'cut short', body: '<InitiateMultipartUploadResult><UploadId>' },
    { name: 'of another document', body: '<ListPartsResult><UploadId>held</UploadId></ListPartsResult>' },
    { name: 'with no body', body: '' },
])(
    'fails on a create answer $name',
    Effect.fnUntraced(function* ({ body }) {
        const client = HttpClient.make((request) => Effect.succeed(HttpClientResponse.fromWeb(request, new Response(body))));
        const failure = yield* uploadObject({ key: 'k', file: FILE, sign: () => Effect.succeed(PresignedUrl.make({ method: 'POST', url: 'https://s3.example.test/k', headers: {} })) }).pipe(Stream.runDrain, Effect.provideService(HttpClient.HttpClient, client), Effect.flip);
        assertTrue(failure._tag === 'ObjectStorageError');
        assert.strictEqual(failure.reason._tag, 'Unavailable');
    }),
);

it.effect(
    'reads every page of the parts an upload holds, ignoring a part past the end of the file',
    Effect.fnUntraced(function* () {
        const pages = [
            `<ListPartsResult><IsTruncated>true</IsTruncated><NextPartNumberMarker>1</NextPartNumberMarker><Part><PartNumber>1</PartNumber><ETag>"a"</ETag><Size>${5 * MIB}</Size></Part></ListPartsResult>`,
            `<ListPartsResult><IsTruncated>false</IsTruncated><Part><PartNumber>2</PartNumber><ETag>"b"</ETag><Size>${5 * MIB}</Size></Part><Part><PartNumber>4</PartNumber><ETag>"d"</ETag><Size>10</Size></Part></ListPartsResult>`,
        ];
        const client = HttpClient.make((request, url) =>
            Effect.succeed(HttpClientResponse.fromWeb(request, new Response({ GET: pages[globalThis.Number(url.searchParams.get('part-number-marker'))], POST: '<CompleteMultipartUploadResult><Key>k</Key></CompleteMultipartUploadResult>' }[request.method === 'GET' ? 'GET' : 'POST'], { headers: { etag: '"c"' } }))),
        );
        const progress = yield* Stream.runCollect(
            uploadObject({ key: 'k', file: FILE, uploadId: 'held', sign: (request) => Effect.succeed(PresignedUrl.make({ method: PresignedUrl.methods[request._tag], url: `https://s3.example.test/k?part-number-marker=${request._tag === 'ListParts' ? (request.partNumberMarker ?? 0) : 0}`, headers: {} })) }),
        ).pipe(Effect.provideService(HttpClient.HttpClient, client));
        assert.deepStrictEqual(
            progress.map(({ uploaded }) => ByteSize.toNumberUnsafe(uploaded)),
            [10 * MIB, 11 * MIB],
        );
    }),
);
