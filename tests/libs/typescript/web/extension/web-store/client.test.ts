import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { WebStoreClient } from '@rasm/web-extension/web-store/client';
import { Array, Config, ConfigProvider, DateTime, Effect, Fiber, FileSystem, Layer, Queue, Redacted, Stream } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const ITEM = 'jpignaibiiemhngfjkcpokkamffknabf';
const PATH = `/v2/publishers/publisher%207/items/${ITEM}`;

const connect = Effect.fnUntraced(function* (...answers: readonly object[]) {
    const requests = yield* Queue.unbounded<{ readonly call: string; readonly query: Readonly<Record<string, readonly string[]>>; readonly body: unknown }>();
    const unused = answers.values();
    const answer = Effect.fnUntraced(function* (request: HttpClientRequest.HttpClientRequest) {
        const { method, url, body } = yield* request.pipe(HttpClientRequest.toWeb, Effect.orDie);
        const { pathname, searchParams } = new URL(url);
        yield* Queue.offer(requests, {
            call: `${method} ${pathname}`,
            query: Object.fromEntries([...new Set(searchParams.keys())].map((name) => [name, searchParams.getAll(name)])),
            body: body === null ? null : yield* Effect.promise(() => (request.headers['content-type'] === 'application/json' ? new Response(body).json() : new Response(body).text())),
        });
        return HttpClientResponse.fromWeb(request, Response.json(unused.next().value ?? {}));
    });
    const store = yield* WebStoreClient.make({ publisher: 'publisher 7', token: Redacted.make('access-9') }).pipe(Effect.provideService(HttpClient.HttpClient, HttpClient.make(answer)));
    return { store, requests: Queue.takeAll(requests) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { change: 'withdraws a submission', act: (store: WebStoreClient['Service']) => store.cancelSubmission(ITEM), call: 'cancelSubmission', body: null },
    { change: 'rolls a release out to more users', act: (store: WebStoreClient['Service']) => store.rollOut(ITEM, 25), call: 'setPublishedDeployPercentage', body: { deployPercentage: 25 } },
    {
        change: 'rolls back to an earlier version',
        act: (store: WebStoreClient['Service']) => store.rollBack(ITEM, { targetCrxVersion: '1.1', newVersion: '1.2.1', rollbackReason: 'Shortcut lost', validateOnly: true }),
        call: 'rollback',
        body: { targetCrxVersion: '1.1', newVersion: '1.2.1', rollbackReason: 'Shortcut lost', validateOnly: true },
    },
])(
    '$change with the request the Web Store API v2 describes',
    Effect.fnUntraced(function* ({ act, call, body }) {
        const { store, requests } = yield* connect();
        yield* act(store);
        assert.deepStrictEqual(yield* requests, [{ call: `POST ${PATH}:${call}`, query: {}, body }]);
    }),
);

it.effect(
    'submits a staged release and returns what the store warns of',
    Effect.fnUntraced(function* () {
        const options = { publishType: 'STAGED_PUBLISH', deployInfos: [{ deployPercentage: 5 }], blockOnWarnings: false } as const;
        const { store, requests } = yield* connect({ state: 'PENDING_REVIEW', warningInfo: { warnings: [{ reason: 'BROAD_HOST_PERMISSIONS', description: 'Broad host permissions delay the review' }] } }, { state: 'PENDING_REVIEW' });
        assert.deepStrictEqual(yield* store.publish(ITEM, options), { state: 'PENDING_REVIEW', warnings: ['Broad host permissions delay the review'] });
        assert.deepStrictEqual(yield* store.publish(ITEM), { state: 'PENDING_REVIEW', warnings: [] });
        assert.deepStrictEqual(yield* requests, [
            { call: `POST ${PATH}:publish`, query: {}, body: options },
            { call: `POST ${PATH}:publish`, query: {}, body: null },
        ]);
    }),
);

it.effect(
    'reads counts sent as text, and a count the store leaves out as zero',
    Effect.fnUntraced(function* () {
        const { store, requests } = yield* connect({ rating: 4.5, ratingCount: '12', fiveStarRatingCount: '9' });
        assert.deepStrictEqual(yield* store.ratings(ITEM), { rating: 4.5, ratingCount: 12, nonEmptyReviewCount: 0, oneStarRatingCount: 0, twoStarRatingCount: 0, threeStarRatingCount: 0, fourStarRatingCount: 0, fiveStarRatingCount: 9 });
        assert.deepStrictEqual(yield* requests, [{ call: `GET ${PATH}/ratingSummary`, query: {}, body: null }]);
    }),
);

it.effect(
    'reads reviews page after page under one filter and order',
    Effect.fnUntraced(function* () {
        const review = { name: 'reviews/1', createTime: '2026-12-01T08:30:00Z', rating: 2, comment: 'Lost my shortcut', authorInfo: { displayName: 'Ada' } };
        const { store, requests } = yield* connect({ reviews: [review], nextPageToken: 'second' }, { reviews: [{ name: 'reviews/2', createTime: '2026-11-30T00:00:00Z', rating: 5 }] });
        const reviews = yield* Stream.runCollect(store.reviews(ITEM, { filter: 'rating<=5', orderBy: 'createTime desc' }));
        assert.deepStrictEqual(reviews, [
            { ...review, createTime: DateTime.makeUnsafe('2026-12-01T08:30:00Z') },
            { name: 'reviews/2', createTime: DateTime.makeUnsafe('2026-11-30T00:00:00Z'), rating: 5, comment: '', authorInfo: { displayName: '' } },
        ]);
        const query = { filter: ['rating<=5'], orderBy: ['createTime desc'] };
        assert.deepStrictEqual(yield* requests, [
            { call: `GET ${PATH}:fetchReviews`, query, body: null },
            { call: `GET ${PATH}:fetchReviews`, query: { ...query, pageToken: ['second'] }, body: null },
        ]);
    }),
);

it.effect(
    'reads the metrics of a span of days by one dimension, page after page',
    Effect.fnUntraced(function* () {
        const { store, requests } = yield* connect(
            { metricRows: [{ date: { year: 2026, month: 11, day: 30 }, dimensionValues: ['IR'], metricValues: [{ metric: 'users', value: '40', uniqueUserCount: '38' }] }], nextPageToken: 'second' },
            { metricRows: [{ date: { year: 2026, month: 12, day: 1 }, dimensionValues: ['IR'], metricValues: [{ metric: 'installs' }] }] },
        );
        const rows = yield* Stream.runCollect(store.metrics(ITEM, { metrics: ['installs', 'users'], dimension: 'country', from: DateTime.makeUnsafe('2026-11-30T23:59:59Z'), to: DateTime.makeUnsafe('2026-12-01T00:00:00Z') }));
        assert.deepStrictEqual(rows, [
            { date: DateTime.makeUnsafe('2026-11-30T00:00:00Z'), dimensionValues: ['IR'], metricValues: [{ metric: 'users', value: 40, uniqueUserCount: 38 }] },
            { date: DateTime.makeUnsafe('2026-12-01T00:00:00Z'), dimensionValues: ['IR'], metricValues: [{ metric: 'installs', value: 0 }] },
        ]);
        const query = { metrics: ['installs', 'users'], dimensions: ['country'], 'timeSpec.firstDate.year': ['2026'], 'timeSpec.firstDate.month': ['11'], 'timeSpec.firstDate.day': ['30'], 'timeSpec.lastDate.year': ['2026'], 'timeSpec.lastDate.month': ['12'], 'timeSpec.lastDate.day': ['1'] };
        assert.deepStrictEqual(yield* requests, [
            { call: `GET ${PATH}:queryMetrics`, query, body: null },
            { call: `GET ${PATH}:queryMetrics`, query: { ...query, pageToken: ['second'] }, body: null },
        ]);
    }),
);

it.layer(layer)((suite) => {
    suite.effect.each([
        { answered: 'SUCCEEDED', processed: [], outcome: 'taken' },
        { answered: 'IN_PROGRESS', processed: ['IN_PROGRESS', 'SUCCEEDED'], outcome: 'taken' },
        { answered: 'FAILED', processed: [], outcome: 'FAILED' },
        { answered: 'IN_PROGRESS', processed: ['IN_PROGRESS', 'FAILED'], outcome: 'FAILED' },
        { answered: 'IN_PROGRESS', processed: [...Array.replicate('IN_PROGRESS', 300), 'SUCCEEDED'], outcome: 'taken' },
    ])(
        'answers $outcome for an upload the store calls $answered, then asks until it states an end',
        Effect.fnUntraced(function* ({ answered, processed, outcome }) {
            const fs = yield* FileSystem.FileSystem;
            const archive = join(yield* fs.makeTempDirectoryScoped(), 'drawing tools.zip');
            yield* fs.writeFileString(archive, 'packed drawing tools');
            const { store, requests } = yield* connect({ uploadState: answered }, ...processed.map((lastAsyncUploadState) => ({ lastAsyncUploadState })));
            const uploading = yield* store.upload(ITEM, archive).pipe(
                Effect.as('taken'),
                Effect.catchReason('ExtensionError', 'Refused', ({ detail }) => Effect.succeed(detail)),
                Effect.forkChild({ startImmediately: true }),
            );
            yield* TestClock.adjust('1 minute').pipe(Effect.repeat({ until: () => uploading.pollUnsafe() !== undefined }));
            const uploaded = yield* Fiber.join(uploading);
            assert.strictEqual(uploaded, outcome);
            assert.deepStrictEqual(yield* requests, [{ call: `POST /upload${PATH}:upload`, query: {}, body: 'packed drawing tools' }, ...processed.map(() => ({ call: `GET ${PATH}:fetchStatus`, query: {}, body: null }))]);
        }, Effect.scoped),
    );
});

it.effect(
    'names the setting a deployment left out',
    Effect.fnUntraced(function* () {
        const settings = Config.all({ publisher: Config.NonEmptyString('PUBLISHER'), token: Config.Redacted('TOKEN') });
        const failed = yield* Layer.build(WebStoreClient.layerConfig(settings)).pipe(
            Effect.scoped,
            Effect.provideService(
                HttpClient.HttpClient,
                HttpClient.make(() => Effect.die('no request')),
            ),
            Effect.provide(ConfigProvider.layer(ConfigProvider.fromUnknown({ PUBLISHER: 'publisher-7' }))),
            Effect.flip,
        );
        assert.include(failed.message, 'TOKEN');
    }),
);
