import { assert, it } from '@effect/vitest';
import { MediaEncoder } from '@rasm/mediaencoder/scripting/application';
import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { Effect, Option } from 'effect';
import { Fixture } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('answers a job a body returns by its group id and batch item id', () =>
    Fixture.hosted().run(
        Effect.map(MediaEncoder.execute(`(function body() {\n    return resolve('${Fixture.JOB}');\n})`), (result) => {
            assert.deepStrictEqual(result, Option.some({ type: 'RenderJob', specifier: Fixture.JOB, valid: true }));
        }),
    ),
);

it.effect.each([
    { path: '/renderJobGroup[@id="g1"]', key: 'group' },
    { path: '/renderJobGroup[@id="g1"]/renderJob[@batchItemID="j1"]', key: 'job' },
    { path: '/progressCategory[@id="p2"]', key: 'category' },
    { path: '/progressCategory[@id="p2"]/progressItem[1]', key: 'progressItem' },
    { path: '/preset[1]', key: 'preset' },
] as const)('resolves $path to the corresponding host object', ({ path, key }) => {
    const host = Fixture.hosted();
    return host.run(
        Effect.gen(function* () {
            const { containment } = yield* MediaEncoder;
            assert.strictEqual(yield* containment.resolve(yield* Fixture.requested(path)), host[key]);
        }),
    );
});

it.effect.each([
    { key: 'group', path: '/renderJobGroup[@id="g1"]' },
    { key: 'category', path: '/progressCategory[@id="p2"]' },
    { key: 'preset', path: '/preset[1]' },
] as const)('references the $key by its own selection rule', ({ key, path }) => {
    const host = Fixture.hosted();
    return host.run(
        Effect.gen(function* () {
            const { containment } = yield* MediaEncoder;
            assert.deepStrictEqual(
                Option.map(containment.reference(host[key]), ({ specifier }) => specifier),
                Option.some(path),
            );
        }),
    );
});

it.effect.each([
    { options: { categories: {} }, path: '/progressCategory[0]', subject: 'progressCategory' },
    { options: { items: {} }, path: '/progressCategory[@id="p2"]/progressItem[0]', subject: 'progressItem' },
    { options: { formats: {} }, path: '/preset[0]', subject: 'preset' },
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

it.effect('refuses a missing mediaencoder module', () =>
    Effect.gen(function* () {
        const failed = yield* Effect.flip(MediaEncoder.pipe(Effect.provide(MediaEncoder.layer)));
        assert.instanceOf(failed, ObjectModelError);
        assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Refused', "require('mediaencoder')"]);
    }).pipe(UxpHostFixture.withHostRequire({})),
);
