import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { ObjectStorageError } from '@rasm/object-storage/errors';
import { Presigned } from '@rasm/object-storage/presigned';
import { uploadObject } from '@rasm/object-storage/upload-object';
import { Array, ByteSize, Effect, Match, Number, Option, Ref, Schedule, Stream } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MIB = 1024 * 1024;
const PARTS = [new Uint8Array(5 * MIB).fill(31), new Uint8Array(5 * MIB).fill(67), new Uint8Array(MIB).fill(119)];
const PART_METHODS = ['PUT:part:1', 'PUT:part:2', 'PUT:part:3'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const fakeSign = (request: typeof Presigned.UploadRequest.Type) =>
    Effect.succeed(
        Presigned.UploadRequest.match(request, {
            PutObject: ({ key }) => Presigned.make({ url: `https://s3.example.test/${key}`, headers: { 'x-op': 'put', 'if-none-match': '*' } }),
            CreateMultipartUpload: ({ key }) => Presigned.make({ url: `https://s3.example.test/${key}?uploads=`, headers: { 'x-op': 'create' } }),
            UploadPart: ({ key, uploadId, partNumber }) => Presigned.make({ url: `https://s3.example.test/${key}?uploadId=${uploadId}&partNumber=${partNumber}`, headers: { 'x-op': 'part' } }),
            CompleteMultipartUpload: ({ key, uploadId }) => Presigned.make({ url: `https://s3.example.test/${key}?uploadId=${uploadId}`, headers: { 'x-op': 'complete' } }),
            ListParts: ({ key, uploadId, partNumberMarker }) =>
                Presigned.make({
                    url: `https://s3.example.test/${key}?uploadId=${uploadId}${partNumberMarker === undefined ? '' : `&marker=${partNumberMarker}`}`,
                    headers: { 'x-op': 'list' },
                }),
            AbortMultipartUpload: ({ key, uploadId }) => Presigned.make({ url: `https://s3.example.test/${key}?uploadId=${uploadId}`, headers: { 'x-op': 'abort' } }),
        }),
    );

const client = (respond: (request: Request) => Effect.Effect<Response>) =>
    HttpClient.make((request) =>
        HttpClientRequest.toWeb(request).pipe(
            Effect.orDie,
            Effect.flatMap(respond),
            Effect.map((response) => HttpClientResponse.fromWeb(request, response)),
        ),
    );

const route = (request: Request) => `${request.method}:${request.headers.get('x-op')}`;
const xml = (body: string) => new Response(body, { status: 200, headers: { 'content-type': 'application/xml' } });
const initiated = (uploadId: string) => xml(`<InitiateMultipartUploadResult><UploadId>${uploadId}</UploadId></InitiateMultipartUploadResult>`);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { label: 'empty blob', size: 0 },
    { label: '5 MiB boundary blob', size: 5 * MIB },
])(
    'uses single PutObject without initiating multipart for $label',
    Effect.fnUntraced(function* ({ size }) {
        const calls = yield* Ref.make<readonly string[]>([]);
        const body = new Uint8Array(size).fill(23);
        const progress = yield* uploadObject({
            key: 'single.bin',
            file: new Blob([body]),
            sign: fakeSign,
            retry: Schedule.recurs(0),
        }).pipe(
            Stream.runCollect,
            Effect.provideService(
                HttpClient.HttpClient,
                client(
                    Effect.fnUntraced(function* (request) {
                        yield* Ref.update(calls, Array.append(route(request)));
                        const uploaded = new Uint8Array(yield* Effect.promise(() => request.arrayBuffer()));
                        assert.strictEqual(new URL(request.url).pathname, '/single.bin');
                        assert.strictEqual(request.headers.get('if-none-match'), '*');
                        assert.strictEqual(uploaded.byteLength, size);
                        assert.isTrue(uploaded.every((byte) => byte === 23));
                        return new Response(null, { status: 200 });
                    }),
                ),
            ),
        );

        assert.deepStrictEqual(yield* Ref.get(calls), ['PUT:put']);
        assert.deepStrictEqual(progress, [
            { uploaded: ByteSize.zero, uploadId: Option.none() },
            { uploaded: ByteSize.bytes(size), uploadId: Option.none() },
        ]);
    }),
);

it.effect(
    'uploads all three distinct multipart slices and completes with the ordered part-number/ETag pairs',
    Effect.fnUntraced(function* () {
        const calls = yield* Ref.make<readonly string[]>([]);
        const completedBodies = yield* Ref.make<readonly string[]>([]);
        const progress = yield* uploadObject({
            key: 'video.mp4',
            file: new Blob(PARTS),
            sign: fakeSign,
            concurrency: 2,
            retry: Schedule.recurs(0),
        }).pipe(
            Stream.runCollect,
            Effect.provideService(
                HttpClient.HttpClient,
                client(
                    Effect.fnUntraced(function* (request) {
                        const url = new URL(request.url);
                        assert.strictEqual(url.pathname, '/video.mp4');
                        return yield* Match.value(route(request)).pipe(
                            Match.when('POST:create', () => Ref.update(calls, Array.append('POST:create')).pipe(Effect.as(initiated('up-100')))),
                            Match.when('PUT:part', () =>
                                Effect.gen(function* () {
                                    const partNumber = globalThis.Number(url.searchParams.get('partNumber'));
                                    const expected = yield* Effect.fromOption(Array.get(PARTS, partNumber - 1)).pipe(Effect.orDie);
                                    const body = new Uint8Array(yield* Effect.promise(() => request.arrayBuffer()));
                                    assert.strictEqual(url.searchParams.get('uploadId'), 'up-100');
                                    assert.strictEqual(body.byteLength, expected.byteLength);
                                    assert.isTrue(
                                        body.every((byte, index) => byte === expected[index]),
                                        `part ${partNumber} bytes`,
                                    );
                                    yield* Ref.update(calls, Array.append(`PUT:part:${partNumber}`));
                                    return new Response(null, { status: 200, headers: { etag: `"etag-${partNumber}"` } });
                                }),
                            ),
                            Match.when('POST:complete', () =>
                                Effect.gen(function* () {
                                    assert.strictEqual(url.searchParams.get('uploadId'), 'up-100');
                                    yield* Ref.update(calls, Array.append('POST:complete'));
                                    yield* Ref.update(completedBodies, Array.append(yield* Effect.promise(() => request.text())));
                                    return xml('<CompleteMultipartUploadResult/>');
                                }),
                            ),
                            Match.orElse((unexpected) => Effect.die(new Error(`unexpected multipart request: ${unexpected}`))),
                        );
                    }),
                ),
            ),
        );

        const observed = yield* Ref.get(calls);
        assert.strictEqual(observed.at(0), 'POST:create');
        assert.deepStrictEqual(observed.slice(1, -1).toSorted(), PART_METHODS);
        assert.strictEqual(observed.at(-1), 'POST:complete');
        const uploaded = progress.map(({ uploaded: size }) => ByteSize.toNumberUnsafe(size));
        assert.strictEqual(uploaded.at(0), 0);
        assert.strictEqual(uploaded.at(-1), 11 * MIB);
        assert.deepStrictEqual(
            Array.zip(uploaded, uploaded.slice(1))
                .map(([before, after]) => after - before)
                .toSorted(Number.Order),
            [MIB, 5 * MIB, 5 * MIB],
        );
        assert.deepStrictEqual(
            progress.map(({ uploadId }) => uploadId),
            Array.makeBy(4, () => Option.some('up-100')),
        );
        assert.deepStrictEqual(yield* Ref.get(completedBodies), ['<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>"etag-1"</ETag></Part><Part><PartNumber>2</PartNumber><ETag>"etag-2"</ETag></Part><Part><PartNumber>3</PartNumber><ETag>"etag-3"</ETag></Part></CompleteMultipartUpload>']);
    }),
);

it.effect(
    'resumes multipart across exactly two ListParts pages, skips intact slices, and re-uploads mismatched sizes',
    Effect.fnUntraced(function* () {
        const markers = yield* Ref.make<readonly (string | null)[]>([]);
        const uploadedParts = yield* Ref.make<readonly number[]>([]);
        const completedBodies = yield* Ref.make<readonly string[]>([]);

        const progress = yield* uploadObject({
            key: 'resume.bin',
            file: new Blob(PARTS),
            sign: fakeSign,
            resume: 'up-42',
            retry: Schedule.recurs(0),
        }).pipe(
            Stream.runCollect,
            Effect.provideService(
                HttpClient.HttpClient,
                client(
                    Effect.fnUntraced(function* (request) {
                        const url = new URL(request.url);
                        assert.strictEqual(url.searchParams.get('uploadId'), 'up-42');
                        return yield* Match.value(route(request)).pipe(
                            Match.when('GET:list', () =>
                                Effect.gen(function* () {
                                    const marker = url.searchParams.get('marker');
                                    yield* Ref.update(markers, Array.append(marker));
                                    return marker === null
                                        ? xml(`<ListPartsResult><IsTruncated>true</IsTruncated><NextPartNumberMarker>1</NextPartNumberMarker><Part><PartNumber>1</PartNumber><ETag>"held-1"</ETag><Size>${5 * MIB}</Size></Part></ListPartsResult>`)
                                        : xml('<ListPartsResult><IsTruncated>false</IsTruncated><Part><PartNumber>2</PartNumber><ETag>"bad-size-2"</ETag><Size>123</Size></Part><Part><PartNumber>99</PartNumber><ETag>"oob"</ETag><Size>10</Size></Part></ListPartsResult>');
                                }),
                            ),
                            Match.when('PUT:part', () => {
                                const partNumber = globalThis.Number(url.searchParams.get('partNumber'));
                                return Ref.update(uploadedParts, Array.append(partNumber)).pipe(Effect.as(new Response(null, { status: 200, headers: { etag: `"fresh-${partNumber}"` } })));
                            }),
                            Match.when('POST:complete', () =>
                                Effect.promise(() => request.text()).pipe(
                                    Effect.tap((body) => Ref.update(completedBodies, Array.append(body))),
                                    Effect.as(xml('<CompleteMultipartUploadResult/>')),
                                ),
                            ),
                            Match.orElse((unexpected) => Effect.die(new Error(`unexpected resume request: ${unexpected}`))),
                        );
                    }),
                ),
            ),
        );

        assert.deepStrictEqual(yield* Ref.get(markers), [null, '1']);
        assert.deepStrictEqual((yield* Ref.get(uploadedParts)).toSorted(Number.Order), [2, 3]);
        assert.strictEqual(progress.at(0)?.uploaded, ByteSize.bytes(5 * MIB));
        assert.strictEqual(progress.at(-1)?.uploaded, ByteSize.bytes(11 * MIB));
        assert.deepStrictEqual(yield* Ref.get(completedBodies), ['<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>"held-1"</ETag></Part><Part><PartNumber>2</PartNumber><ETag>"fresh-2"</ETag></Part><Part><PartNumber>3</PartNumber><ETag>"fresh-3"</ETag></Part></CompleteMultipartUpload>']);
    }),
);

it.effect.each([
    { label: 'fresh default', resume: undefined, abortOnError: undefined, expected: ['up-fresh'] },
    { label: 'fresh explicit opt-out', resume: undefined, abortOnError: false, expected: [] },
    { label: 'resumed default', resume: 'up-keep', abortOnError: undefined, expected: [] },
    { label: 'resumed explicit opt-in', resume: 'up-drop', abortOnError: true, expected: ['up-drop'] },
])(
    'missing ETag fails put and applies abort policy: $label',
    Effect.fnUntraced(function* ({ resume, abortOnError, expected }) {
        const aborts = yield* Ref.make<readonly string[]>([]);
        const failure = yield* uploadObject({
            key: 'a.bin',
            file: new Blob(PARTS),
            sign: fakeSign,
            resume,
            abortOnError,
            retry: Schedule.recurs(0),
        }).pipe(
            Stream.runCollect,
            Effect.provideService(
                HttpClient.HttpClient,
                client((request) =>
                    Match.value(route(request)).pipe(
                        Match.when('POST:create', () => Effect.succeed(initiated('up-fresh'))),
                        Match.when('GET:list', () => Effect.succeed(xml('<ListPartsResult><IsTruncated>false</IsTruncated></ListPartsResult>'))),
                        Match.when('DELETE:abort', () => Ref.update(aborts, Array.append(new URL(request.url).searchParams.get('uploadId') ?? '')).pipe(Effect.as(new Response(null, { status: 204 })))),
                        Match.when('PUT:part', () => Effect.succeed(new Response(null, { status: 200 }))),
                        Match.orElse((unexpected) => Effect.die(new Error(`unexpected request after missing ETag: ${unexpected}`))),
                    ),
                ),
            ),
            Effect.flip,
        );
        assertInstanceOf(failure, ObjectStorageError);
        assert.strictEqual(failure.reason._tag, 'Unavailable');
        assert.strictEqual(failure.operation, 'put');
        assert.deepStrictEqual(failure.key, Option.some('a.bin'));
        assert.deepStrictEqual(yield* Ref.get(aborts), expected);
    }),
);

it.effect.each(['<Broken><NoUploadId/></Broken>', '<InitiateMultipartUploadResult><UploadId/></InitiateMultipartUploadResult>', '<InitiateMultipartUploadResult><UploadId>'])(
    'rejects malformed or incomplete create response %s before any part is sent',
    Effect.fnUntraced(function* (body) {
        const calls = yield* Ref.make<readonly string[]>([]);
        const failure = yield* uploadObject({
            key: 'bad.bin',
            file: new Blob(PARTS),
            sign: fakeSign,
            retry: Schedule.recurs(0),
        }).pipe(
            Stream.runCollect,
            Effect.provideService(
                HttpClient.HttpClient,
                client((request) => Ref.update(calls, Array.append(route(request))).pipe(Effect.as(xml(body)))),
            ),
            Effect.flip,
        );
        assertInstanceOf(failure, ObjectStorageError);
        assert.strictEqual(failure.reason._tag, 'Unavailable');
        assert.strictEqual(failure.operation, 'put');
        assert.deepStrictEqual(yield* Ref.get(calls), ['POST:create']);
    }),
);

it.effect(
    'retries a transient single-PUT 503 exactly once with the original request',
    Effect.fnUntraced(function* () {
        const attempts = yield* Ref.make<readonly string[]>([]);
        const result = yield* uploadObject({
            key: 'retry.bin',
            file: new Blob(['retry body']),
            sign: fakeSign,
            retry: Schedule.recurs(1),
        }).pipe(
            Stream.runCollect,
            Effect.provideService(
                HttpClient.HttpClient,
                client(
                    Effect.fnUntraced(function* (request) {
                        assert.strictEqual(route(request), 'PUT:put');
                        const text = yield* Effect.promise(() => request.text());
                        const previous = yield* Ref.getAndUpdate(attempts, Array.append(text));
                        return previous.length === 0 ? new Response('busy', { status: 503 }) : new Response(null, { status: 200 });
                    }),
                ),
            ),
        );

        assert.deepStrictEqual(yield* Ref.get(attempts), ['retry body', 'retry body']);
        assert.deepStrictEqual(result, [
            { uploaded: ByteSize.zero, uploadId: Option.none() },
            { uploaded: ByteSize.bytes(10), uploadId: Option.none() },
        ]);
    }),
);
