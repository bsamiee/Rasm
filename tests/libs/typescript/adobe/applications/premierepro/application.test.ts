import { assert, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { PremierePro } from '@rasm/premierepro/scripting/application';
import { SearchError } from '@rasm/search/errors';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { Effect, Option, Schema, Struct } from 'effect';
import { Fixture } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('answers sequence body returns by its guid', () =>
    Fixture.hosted(true).run(
        Effect.map(PremierePro.execute("(function body() {\n    return resolve('/project/sequence[1]');\n})"), (result) => {
            assert.deepStrictEqual(result, Option.some({ type: 'Sequence', specifier: '/project/sequence[@guid="b2"]', valid: true, name: 'Final' }));
        }),
    ),
);

it.effect('resolves the current project and returns its sequences', () => {
    const host = Fixture.hosted(true);
    return host.run(
        Effect.gen(function* () {
            const snapshot = yield* PremierePro.snapshot;
            assert.strictEqual(yield* snapshot.containment.resolve(yield* Fixture.requested('/project')), host.project);

            assert.deepStrictEqual<readonly unknown[]>(snapshot.sequences, host.sequences);
        }),
    );
});

it.effect('exposes no sequences and refuses project resolution when no project is open', () =>
    Fixture.hosted(true, { activeProject: () => Promise.resolve(null) }).run(
        Effect.gen(function* () {
            const snapshot = yield* PremierePro.snapshot;
            assert.deepStrictEqual(snapshot.sequences, []);
            const failed = yield* Effect.flip(snapshot.containment.resolve(yield* Fixture.requested('/project')));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject, failed.query], ['Missing', 'project', Option.some('/project')]);
        }),
    ),
);

it.effect.each([
    { activeProject: () => Promise.reject(new Error('project unavailable')), subject: 'active project' },
    { activeProject: () => Promise.resolve({ name: 'Offline.prproj', getSequences: () => Promise.reject(new Error('sequences unavailable')) }), subject: 'sequences of project Offline.prproj' },
])('refuses a rejected async host call for $subject', ({ activeProject, subject }) =>
    Fixture.hosted(true, { activeProject }).run(
        Effect.gen(function* () {
            const failed = yield* Effect.flip(PremierePro.snapshot);
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Refused', subject]);
        }),
    ),
);

it.effect.each(['Project', 'Exporter', 'EventManager', 'Constants'] as const)('rejects a malformed host module missing %s', (key) =>
    Effect.gen(function* () {
        const failed = yield* Effect.flip(PremierePro.pipe(Effect.provide(PremierePro.layer), UxpHostFixture.withHostRequire({ premierepro: Struct.omit({ Project: {}, Exporter: {}, EventManager: {}, Constants: {} }, [key]) })));
        assert.instanceOf(failed, Schema.SchemaError);
    }),
);
