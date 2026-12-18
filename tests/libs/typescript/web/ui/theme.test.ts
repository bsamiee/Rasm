import { assert, it } from '@effect/vitest';
import { ErrorSummary } from '@rasm/web-ui/form/error-summary';
import { Theme } from '@rasm/web-ui/theme';
import { Duration, Effect } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { rule: 'two space steps below the base', field: 'space', refused: { space: { ratio: 2, steps: { negative: 2, positive: 1 } } }, accepted: { space: { ratio: 2, steps: { negative: 3, positive: 1 } } } },
    { rule: 'a space pair past the last step', field: 'space', refused: { space: { ratio: 2, steps: { negative: 3, positive: 1 }, pairs: [[-3, 2]] } }, accepted: { space: { ratio: 2, steps: { negative: 3, positive: 1 }, pairs: [[-3, 1]] } } },
    { rule: 'a spring that never settles', field: 'motion', refused: { motion: { base: Duration.millis(200), ratio: 2, steps: 2, bounce: 1 } }, accepted: { motion: { base: Duration.millis(200), ratio: 2, steps: 2, bounce: 0.9 } } },
    { rule: 'two shadow levels', field: 'elevation', refused: { elevation: { levels: 2, ratio: 2, strength: 0.1 } }, accepted: { elevation: { levels: 3, ratio: 2, strength: 0.1 } } },
    { rule: 'a stack without its sticky level', field: 'layers', refused: { layers: ['raised'] }, accepted: { layers: ['raised', 'sticky'] } },
    { rule: 'a single column', field: 'containers', refused: { containers: { measure: 42, columns: 1 } }, accepted: { containers: { measure: 42, columns: 2 } } },
    { rule: 'a negative radius', field: 'radius', refused: { radius: -0.25 }, accepted: { radius: 0 } },
] satisfies readonly { readonly rule: string; readonly field: string; readonly refused: Parameters<typeof Theme.make>[0]; readonly accepted: Parameters<typeof Theme.make>[0] }[])(
    'refuses $rule at $field',
    Effect.fnUntraced(function* ({ field, refused, accepted }) {
        const issue = yield* Effect.flip(Theme.makeEffect(refused));

        assert.strictEqual(ErrorSummary.lines(issue)[0]?.path[0], field);
        yield* Theme.makeEffect(accepted);
    }),
);
