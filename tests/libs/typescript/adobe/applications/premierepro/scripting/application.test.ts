import { assert, it } from '@effect/vitest';
import { Premiere } from '@rasm/premierepro/scripting/application';
import { Effect, Option } from 'effect';
import { vi } from 'vitest';
import { Fixture } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock(import('adobe:uxp'), () => ({}));
vi.mock(import('adobe:fs'), () => ({}));

it.effect('answers a sequence a body returns by its guid', () =>
    Fixture.hosted(true).run(
        Effect.map(Premiere.execute("(function body() {\n    return resolve('/project/sequence[1]');\n})"), (result) => {
            assert.deepStrictEqual(result, Option.some({ type: 'Sequence', specifier: '/project/sequence[@guid="b2"]', valid: true, name: 'Final' }));
        }),
    ),
);
