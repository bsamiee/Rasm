import axe from 'axe-core';
import { Array, Cause, Effect } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WCAG_AA_TAGS = ['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', 'wcag22aa'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatTarget = (target: axe.UnlabelledFrameSelector): string => target.map((segment) => (Array.isArray(segment) ? segment.join(' >>> ') : segment)).join(' ');

const formatViolations = (violations: readonly axe.Result[]): string =>
    violations
        .map(({ id, impact, help, helpUrl, nodes }) => {
            const targets = nodes.map(({ target }) => formatTarget(target)).join(', ');
            return `[${impact ?? 'unknown'}] ${id}: ${help} (${helpUrl}) -> ${targets}`;
        })
        .join('\n');

const check = (context: axe.ElementContext = document, options?: axe.RunOptions): Effect.Effect<axe.AxeResults, Cause.UnknownError> =>
    Effect.tryPromise({
        try: () => axe.run(context, { runOnly: { type: 'tag', values: [...WCAG_AA_TAGS] }, ...options }),
        catch: (cause) => new Cause.UnknownError(cause, 'axe-core execution failed'),
    });

const assertAccessible = (context: axe.ElementContext = document, options?: axe.RunOptions): Effect.Effect<axe.AxeResults, Cause.UnknownError> =>
    Effect.filterOrFail(
        check(context, options),
        ({ violations }) => violations.length === 0,
        ({ violations }) => new Cause.UnknownError(violations, `Accessibility violations:\n${formatViolations(violations)}`),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Accessibility = { tags: WCAG_AA_TAGS, formatViolations, check, assertAccessible } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Accessibility };
