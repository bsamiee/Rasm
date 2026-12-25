import { assert, it } from '@effect/vitest';
import { WebStoreClient } from '@rasm/web-extension/web-store/client';
import { ConfigProvider, DateTime, Effect, Option, Queue, Schema, Stream } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';

// --- [FIXTURES] ------------------------------------------------------------------------

const ITEM = 'jpignaibiiemhngfjkcpokkamffknabf';
const PATH = `/v2/publishers/publisher%207/items/${ITEM}`;

const connect = Effect.fnUntraced(function* (...answers: readonly object[]) {
    const requests = yield* Queue.unbounded<{ readonly call: string; readonly query: Readonly<Record<string, readonly string[]>>; readonly body: unknown }>();
    const unused = answers.values();
    const answer = Effect.fnUntraced(function* (request: HttpClientRequest.HttpClientRequest) {
        const { method, url, body } = yield* request.pipe(HttpClientRequest.toWeb, Effect.orDie);
        const { pathname, searchParams } = new URL(url);
        yield* Queue.offer(requests, { call: `${method} ${pathname}`, query: Object.fromEntries([...new Set(searchParams.keys())].map((name) => [name, searchParams.getAll(name)])), body: body === null ? null : yield* Effect.promise(() => new Response(body).json()) });
        return HttpClientResponse.fromWeb(request, Response.json(unused.next().value ?? {}));
    });
    const store = yield* Schema.decodeEffect(WebStoreClient.Variables)({}).pipe(
        Effect.flatMap(WebStoreClient.connect),
        Effect.flatMap(Effect.fromOption),
        Effect.provideService(HttpClient.HttpClient, HttpClient.make(answer)),
        Effect.provide(ConfigProvider.layer(ConfigProvider.fromUnknown({ CHROME_WEB_STORE_TOKEN: 'access-9', CHROME_WEB_STORE_PUBLISHER: 'publisher 7' }))),
    );
    return { store, requests: Queue.takeAll(requests) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { change: 'withdraws a submission', act: (store: WebStoreClient) => store.cancelSubmission(ITEM), call: 'cancelSubmission', body: null },
    { change: 'rolls a release out to more users', act: (store: WebStoreClient) => store.rollOut(ITEM, 25), call: 'setPublishedDeployPercentage', body: { deployPercentage: 25 } },
    {
        change: 'rolls back to an earlier version',
        act: (store: WebStoreClient) => store.rollBack(ITEM, { targetCrxVersion: '1.1', newVersion: '1.2.1', rollbackReason: 'Shortcut lost', validateOnly: true }),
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

it.effect(
    'connects to no store while a variable it reads is unset',
    Effect.fnUntraced(function* () {
        const store = yield* Schema.decodeEffect(WebStoreClient.Variables)({ credential: 'STORE_TOKEN' }).pipe(
            Effect.flatMap(WebStoreClient.connect),
            Effect.provideService(
                HttpClient.HttpClient,
                HttpClient.make(() => Effect.die('no request')),
            ),
            Effect.provide(ConfigProvider.layer(ConfigProvider.fromUnknown({ CHROME_WEB_STORE_TOKEN: 'access-9', CHROME_WEB_STORE_PUBLISHER: 'publisher 7' }))),
        );
        assert.deepStrictEqual(store, Option.none());
    }),
);
