import { assert, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Specifier } from '@rasm/object-model/specifier';
import { PremierePro } from '@rasm/premierepro/scripting/application';
import { hostRequire } from '@rasm/testing/adobe/host-require';
import { Effect, Schema } from 'effect';
import { vi } from 'vitest';
import { FakePremierePro, premiereProTestLayer } from '#/fake-premiere-pro';

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(premiereProTestLayer, { buildPerTest: true })('PremierePro', (suite) => {
    suite.effect('answers a script returning a sequence with its guid', () => Effect.map(PremierePro.execute("(function () { return resolve('/project/sequence[1]'); })"), (answer) => assertSome(answer, { type: 'Sequence', specifier: '/project/sequence[@guid="b2"]', valid: true, name: 'Final' })));

    suite.effect(
        'finds no project and no sequences while none is open',
        Effect.fnUntraced(function* () {
            const { Project } = yield* FakePremierePro;
            vi.spyOn(Project, 'getActiveProject').mockResolvedValue(null);
            const { sequences, containment } = yield* PremierePro.snapshot;
            assert.isEmpty(sequences);
            const failed = yield* Effect.flip(containment.resolve(yield* Specifier.parse('/project')));
            assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Missing', 'project']);
        }),
    );
});

it.effect(
    'refuses an application module missing a member',
    Effect.fnUntraced(function* () {
        vi.stubGlobal('require', hostRequire({ premierepro: { Project: {}, Exporter: {}, EventManager: {} } }));
        assert.instanceOf(yield* Effect.flip(PremierePro.make), Schema.SchemaError);
    }),
);
