import { assert, it } from '@effect/vitest';
import { PremierePro } from '@rasm/premierepro/scripting/application';
import { SearchError } from '@rasm/search/errors';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { Effect, Option, Schema } from 'effect';
import { Fixture } from '#/fake-application';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('answers sequence body returns by its guid', () =>
    Fixture.hosted(true).run(
        Effect.map(PremierePro.execute("(function body() {\n    return resolve('/project/sequence[1]');\n})"), (result) => {
            assert.deepStrictEqual(result, Option.some({ type: 'Sequence', specifier: '/project/sequence[@guid="b2"]', valid: true, name: 'Final' }));
        }),
    ),
);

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

it.effect('rejects a host module missing a member', () =>
    Effect.gen(function* () {
        const failed = yield* Effect.flip(PremierePro.pipe(Effect.provideServiceEffect(PremierePro, PremierePro.make), UxpHostFixture.withHostRequire({ premierepro: { Project: {}, Exporter: {}, EventManager: {} } })));
        assert.instanceOf(failed, Schema.SchemaError);
    }),
);
