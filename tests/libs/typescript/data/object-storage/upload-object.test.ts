import { assert, it } from '@effect/vitest';
import { Presigned } from '@rasm/object-storage/presigned';
import { uploadObject } from '@rasm/object-storage/upload-object';
import { ByteSize, Effect, Fiber, Layer, Match, Number, Option, Order, Schedule, Stream } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MIB = 1024 * 1024;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fakeSign = (request: typeof Presigned.UploadRequest.Type) =>
    Effect.succeed(
        Presigned.UploadRequest.match(request, {
            PutObject: ({ key }) => Presigned.make({ url: `https://s3.fake/${key}`, headers: { 'x-op': 'put', 'if-none-match': '*' } }),
            CreateMultipartUpload: ({ key }) => Presigned.make({ url: `https://s3.fake/${key}?uploads=`, headers: { 'x-op': 'create' } }),
            UploadPart: ({ key, uploadId, partNumber }) => Presigned.make({ url: `https://s3.fake/${key}?uploadId=${uploadId}&partNumber=${partNumber}`, headers: { 'x-op': 'part' } }),
            CompleteMultipartUpload: ({ key, uploadId }) => Presigned.make({ url: `https://s3.fake/${key}?uploadId=${uploadId}`, headers: { 'x-op': 'complete' } }),
            ListParts: ({ key, uploadId, partNumberMarker }) =>
                Presigned.make({
                    url: `https://s3.fake/${key}?uploadId=${uploadId}${partNumberMarker === undefined ? '' : `&marker=${partNumberMarker}`}`,
                    headers: { 'x-op': 'list' },
                }),
            AbortMultipartUpload: ({ key, uploadId }) => Presigned.make({ url: `https://s3.fake/${key}?uploadId=${uploadId}`, headers: { 'x-op': 'abort' } }),
        }),
    );

const clientLayer = (fetchImpl: typeof fetch) => FetchHttpClient.layer.pipe(Layer.provide(Layer.succeed(FetchHttpClient.Fetch, fetchImpl)));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { label: '0-byte blob', size: 0 },
    { label: '5 MiB boundary blob', size: 5 * MIB },
])(
    'uses single PutObject without initiating multipart for $label',
    Effect.fnUntraced(function* ({ size }) {
        const calls: string[] = [];

        const progress = yield* uploadObject({
            key: 'single.bin',
            file: new Blob([new Uint8Array(size)]),
            sign: fakeSign,
            retry: Schedule.recurs(0),
        }).pipe(
            Stream.runCollect,
            Effect.provide(
                clientLayer(async (input, init) => {
                    const request = new Request(input, init);
                    const body = await request.arrayBuffer();
                    calls.push(`${request.method}:${request.headers.get('x-op')}:${body.byteLength}`);
                    return new Response(null, { status: 200 });
                }),
            ),
        );

        assert.deepStrictEqual(calls, [`PUT:put:${size}`]);
        assert.deepStrictEqual(progress, [
            { uploaded: ByteSize.zero, uploadId: Option.none() },
            { uploaded: ByteSize.bytes(size), uploadId: Option.none() },
        ]);
    }),
);

it.effect(
    'uploads >5 MiB blob as multipart and writes CompleteMultipartUpload XML sorted by partNumber',
    Effect.fnUntraced(function* () {
        const partSizes: number[] = [];
        const completedBodies: string[] = [];
        const total = 11 * MIB;

        const progress = yield* uploadObject({
            key: 'video.mp4',
            file: new Blob([new Uint8Array(total)]),
            sign: fakeSign,
            concurrency: 2,
            retry: Schedule.recurs(0),
        }).pipe(
            Stream.runCollect,
            Effect.provide(
                clientLayer((input, init) => {
                    const request = new Request(input, init);
                    const url = new URL(request.url);
                    return Match.value(request.headers.get('x-op')).pipe(
                        Match.when('create', () => Promise.resolve(new Response('<InitiateMultipartUploadResult><UploadId>up-100</UploadId></InitiateMultipartUploadResult>', { status: 200 }))),
                        Match.when('part', () => {
                            const partNumber = url.searchParams.get('partNumber') ?? '0';
                            return request.arrayBuffer().then((buffer) => {
                                partSizes.push(buffer.byteLength);
                                return new Response(null, { status: 200, headers: { etag: `"etag-${partNumber}"` } });
                            });
                        }),
                        Match.orElse(() =>
                            request.text().then((xml) => {
                                completedBodies.push(xml);
                                return new Response('<CompleteMultipartUploadResult/>', { status: 200 });
                            }),
                        ),
                    );
                }),
            ),
        );

        assert.deepStrictEqual(partSizes.toSorted(Order.flip(Number.Order)), [5 * MIB, 5 * MIB, MIB]);
        assert.strictEqual(progress.at(0)?.uploaded, ByteSize.zero);
        assert.strictEqual(progress.at(-1)?.uploaded, ByteSize.bytes(total));
        assert.deepStrictEqual(progress.at(-1)?.uploadId, Option.some('up-100'));
        assert.strictEqual(completedBodies.length, 1);
        assert.strictEqual(
            completedBodies[0],
            '<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>"etag-1"</ETag></Part><Part><PartNumber>2</PartNumber><ETag>"etag-2"</ETag></Part><Part><PartNumber>3</PartNumber><ETag>"etag-3"</ETag></Part></CompleteMultipartUpload>',
        );
    }),
);

it.effect(
    'resumes multipart upload across paginated ListParts, skips valid parts, and re-uploads mismatched sizes',
    Effect.fnUntraced(function* () {
        const uploadedParts: number[] = [];
        const completedBodies: string[] = [];

        const progress = yield* uploadObject({
            key: 'resume.bin',
            file: new Blob([new Uint8Array(11 * MIB)]),
            sign: fakeSign,
            resume: 'up-42',
            retry: Schedule.recurs(0),
        }).pipe(
            Stream.runCollect,
            Effect.provide(
                clientLayer((input, init) => {
                    const request = new Request(input, init);
                    const url = new URL(request.url);
                    return Match.value(request.headers.get('x-op')).pipe(
                        Match.when('list', () =>
                            Promise.resolve(
                                url.searchParams.get('marker') === null
                                    ? new Response(
                                          `<ListPartsResult><IsTruncated>true</IsTruncated><NextPartNumberMarker>1</NextPartNumberMarker><Part><PartNumber>1</PartNumber><ETag>"held-1"</ETag><Size>${5 * MIB}</Size></Part></ListPartsResult>`,
                                          { status: 200 },
                                      )
                                    : new Response(
                                          '<ListPartsResult><IsTruncated>false</IsTruncated><Part><PartNumber>2</PartNumber><ETag>"bad-size-2"</ETag><Size>123</Size></Part><Part><PartNumber>99</PartNumber><ETag>"oob"</ETag><Size>10</Size></Part></ListPartsResult>',
                                          { status: 200 },
                                      ),
                            ),
                        ),
                        Match.when('part', () => {
                            const partNumber = globalThis.Number(url.searchParams.get('partNumber'));
                            uploadedParts.push(partNumber);
                            return Promise.resolve(new Response(null, { status: 200, headers: { etag: `"fresh-${partNumber}"` } }));
                        }),
                        Match.orElse(() =>
                            request.text().then((xml) => {
                                completedBodies.push(xml);
                                return new Response('<CompleteMultipartUploadResult/>', { status: 200 });
                            }),
                        ),
                    );
                }),
            ),
        );

        assert.deepStrictEqual(uploadedParts.toSorted(Number.Order), [2, 3]);
        assert.strictEqual(progress.at(0)?.uploaded, ByteSize.bytes(5 * MIB));
        assert.strictEqual(progress.at(-1)?.uploaded, ByteSize.bytes(11 * MIB));
        assert.strictEqual(
            completedBodies[0],
            '<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>"held-1"</ETag></Part><Part><PartNumber>2</PartNumber><ETag>"fresh-2"</ETag></Part><Part><PartNumber>3</PartNumber><ETag>"fresh-3"</ETag></Part></CompleteMultipartUpload>',
        );
    }),
);

it.effect(
    'aborts fresh multipart on failure by default, keeps resumed upload open unless abortOnError is true',
    Effect.fnUntraced(function* () {
        const aborts: string[] = [];
        const fetchImpl: typeof fetch = (input, init) => {
            const request = new Request(input, init);
            const id = new URL(request.url).searchParams.get('uploadId') ?? '';
            return Promise.resolve(
                Match.value(request.headers.get('x-op')).pipe(
                    Match.when('create', () => new Response('<InitiateMultipartUploadResult><UploadId>up-fresh</UploadId></InitiateMultipartUploadResult>', { status: 200 })),
                    Match.when('list', () => new Response('<ListPartsResult><IsTruncated>false</IsTruncated></ListPartsResult>', { status: 200 })),
                    Match.when('abort', () => {
                        aborts.push(id);
                        return new Response(null, { status: 204 });
                    }),
                    Match.orElse(() => new Response('missing etag', { status: 200 })),
                ),
            );
        };

        const file = new Blob([new Uint8Array(6 * MIB)]);

        const freshFailure = yield* uploadObject({ key: 'a.bin', file, sign: fakeSign, retry: Schedule.recurs(0) }).pipe(
            Stream.runCollect,
            Effect.provide(clientLayer(fetchImpl)),
            Effect.flip,
        );
        assert.strictEqual(freshFailure._tag, 'ObjectStorageError');
        assert.deepStrictEqual(aborts, ['up-fresh']);

        const resumeKept = yield* uploadObject({ key: 'a.bin', file, sign: fakeSign, resume: 'up-keep', retry: Schedule.recurs(0) }).pipe(
            Stream.runCollect,
            Effect.provide(clientLayer(fetchImpl)),
            Effect.flip,
        );
        assert.strictEqual(resumeKept._tag, 'ObjectStorageError');
        assert.deepStrictEqual(aborts, ['up-fresh']);

        const resumeAborted = yield* uploadObject({ key: 'a.bin', file, sign: fakeSign, resume: 'up-drop', abortOnError: true, retry: Schedule.recurs(0) }).pipe(
            Stream.runCollect,
            Effect.provide(clientLayer(fetchImpl)),
            Effect.flip,
        );
        assert.strictEqual(resumeAborted._tag, 'ObjectStorageError');
        assert.deepStrictEqual(aborts, ['up-fresh', 'up-drop']);
    }),
);

it.effect(
    'fails with Unavailable on malformed XML and retries transient 503 via TestClock',
    Effect.fnUntraced(function* () {
        const badXmlFailure = yield* uploadObject({
            key: 'bad.bin',
            file: new Blob([new Uint8Array(6 * MIB)]),
            sign: fakeSign,
            retry: Schedule.recurs(0),
        }).pipe(
            Stream.runCollect,
            Effect.provide(clientLayer(() => Promise.resolve(new Response('<Broken><NoUploadId/></Broken>', { status: 200 })))),
            Effect.flip,
        );
        assert.strictEqual(badXmlFailure._tag, 'ObjectStorageError');

        const attempts: number[] = [];
        const fiber = yield* Effect.forkChild(
            uploadObject({
                key: 'retry.bin',
                file: new Blob([new Uint8Array(10)]),
                sign: fakeSign,
                retry: Schedule.spaced('1 second').pipe(Schedule.upTo({ times: 2 })),
            }).pipe(
                Stream.runCollect,
                Effect.provide(
                    clientLayer(() => {
                        attempts.push(1);
                        return Promise.resolve(attempts.length === 1 ? new Response('busy', { status: 503 }) : new Response(null, { status: 200 }));
                    }),
                ),
            ),
        );
        yield* TestClock.adjust('1 second');
        const result = yield* Fiber.join(fiber);

        assert.strictEqual(attempts.length, 2);
        assert.strictEqual(result.at(-1)?.uploaded, ByteSize.bytes(10));
    }),
);
