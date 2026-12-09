import axe from 'axe-core';
import { Cause, Effect, Formatter } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Accessibility = {
    tags: ['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', 'wcag22aa'],
    assert: (context: axe.ElementContext) =>
        Effect.promise(() => axe.run(context, { runOnly: [...Accessibility.tags] })).pipe(
            Effect.filterOrFail(
                ({ violations }) => violations.length === 0,
                ({ violations }) => new Cause.UnknownError(violations, `WCAG 2.2 AA violations: ${Formatter.format(violations.map(({ id, impact, help, nodes }) => ({ id, impact, help, targets: nodes.map(({ target }) => target) })))}`),
            ),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Accessibility };
