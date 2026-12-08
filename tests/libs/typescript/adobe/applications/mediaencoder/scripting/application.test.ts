import { assert, it } from '@effect/vitest';
import { MediaEncoder } from '@rasm/mediaencoder/scripting/application';
import { Effect, Option } from 'effect';
import { vi } from 'vitest';
import { Fixture } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock(import('adobe:uxp'), () => ({}));
vi.mock(import('adobe:fs'), () => ({}));

it.effect('answers a job a body returns by its group id and batch item id', () =>
    Fixture.hosted(true).run(
        Effect.map(MediaEncoder.execute(`(function body() {\n    return resolve('${Fixture.JOB}');\n})`), (result) => {
            assert.deepStrictEqual(result, Option.some({ type: 'RenderJob', specifier: Fixture.JOB, valid: true }));
        }),
    ),
);
