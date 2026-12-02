import { assert, it } from '@effect/vitest';
import { execute } from '@rasm/mediaencoder/scripting/application';
import { Effect, Option } from 'effect';
import { vi } from 'vitest';
import { hosted, JOB } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock(import('adobe:uxp'), () => ({}));
vi.mock(import('adobe:fs'), () => ({}));

it.effect('answers a job a body returns by its group id and batch item id, the keys getJobGroup and getJob take', () =>
    hosted(true).run(
        Effect.map(execute(`(function body() {\n    return resolve('${JOB}');\n})`), (result) => {
            assert.deepStrictEqual(result, Option.some({ type: 'RenderJob', specifier: JOB, valid: true }));
        }),
    ),
);
