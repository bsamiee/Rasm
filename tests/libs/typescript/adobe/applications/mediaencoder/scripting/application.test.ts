import { assert, it } from '@effect/vitest';
import { MediaEncoder } from '@rasm/mediaencoder/scripting/application';
import { SearchError } from '@rasm/search/errors';
import { Effect, Option } from 'effect';
import { Fixture } from '#/fake-application';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('answers a job a body returns by its group id and batch item id', () =>
    Fixture.hosted().run(
        Effect.map(MediaEncoder.execute(`(function body() {\n    return resolve('${Fixture.JOB}');\n})`), (result) => {
            assert.deepStrictEqual(result, Option.some({ type: 'RenderJob', specifier: Fixture.JOB, valid: true }));
        }),
    ),
);

it.effect.each([
    { path: '/renderJobGroup[@id="g1"]/renderJob[@batchItemID="j1"]', key: 'job' },
    { path: '/progressCategory[@id="p2"]/progressItem[1]', key: 'progressItem' },
] as const)('resolves $path to the corresponding host object', ({ path, key }) => {
    const host = Fixture.hosted();
    return host.run(
        Effect.gen(function* () {
            const { containment } = yield* MediaEncoder;
            assert.strictEqual(yield* containment.resolve(yield* Fixture.requested(path)), host[key]);
        }),
    );
});

it.effect('references a preset, which states no key, by its index', () => {
    const host = Fixture.hosted();
    return host.run(
        Effect.gen(function* () {
            const { containment } = yield* MediaEncoder;
            assert.deepStrictEqual(
                Option.map(containment.reference(host.preset), ({ specifier }) => specifier),
                Option.some('/preset[1]'),
            );
        }),
    );
});

it.effect.each([
    { options: { categories: {} }, path: '/progressCategory[0]', subject: 'progressCategory' },
    { options: { presets: () => ({}) }, path: '/preset[0]', subject: 'preset' },
])('treats an invalid host collection at $path as missing', ({ options, path, subject }) =>
    Fixture.hosted(options).run(
        Effect.gen(function* () {
            const { containment } = yield* MediaEncoder;
            const failed = yield* Effect.flip(containment.resolve(yield* Fixture.requested(path)));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject, failed.query], ['Missing', subject, Option.some(path)]);
        }),
    ),
);
