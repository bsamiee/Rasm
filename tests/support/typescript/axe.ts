import axe from 'axe-core';
import { Array, Effect, ErrorReporter, Match, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WCAG_AA_TAGS = ['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', 'wcag22aa'] as const;

// --- [ERRORS] --------------------------------------------------------------------------

const AccessibilityReason = Schema.TaggedUnion({
    Execution: {},
    Violations: { violations: Schema.Array(Schema.Unknown) },
});

class AccessibilityError extends Schema.TaggedError<AccessibilityError, { readonly brand: unique symbol }>()('AccessibilityError', {
    reason: AccessibilityReason,
    message: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
}) {
    override get [ErrorReporter.severity]() {
        return Match.valueTags(this.reason, {
            Execution: () => 'Error' as const,
            Violations: () => 'Warn' as const,
        });
    }

    override get [ErrorReporter.attributes]() {
        return { reason: this.reason._tag };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatTarget = (target: axe.UnlabelledFrameSelector): string => target.map((segment) => (Array.isArray(segment) ? segment.join(' >>> ') : segment)).join(' ');

const formatViolations = (violations: readonly axe.Result[]): string =>
    violations
        .map(({ id, impact, help, helpUrl, nodes }) => {
            const targets = nodes.map(({ target }) => formatTarget(target)).join(', ');
            return `[${impact ?? 'unknown'}] ${id}: ${help} (${helpUrl}) -> ${targets}`;
        })
        .join('\n');

const check = (context: axe.ElementContext = document, options?: axe.RunOptions): Effect.Effect<axe.AxeResults, AccessibilityError> =>
    Effect.tryPromise({
        try: () => axe.run(context, { runOnly: { type: 'tag', values: [...WCAG_AA_TAGS] }, ...options }),
        catch: (cause) => AccessibilityError.make({ reason: { _tag: 'Execution' }, message: 'axe-core execution failed', cause }),
    });

const assertAccessible = (context: axe.ElementContext = document, options?: axe.RunOptions): Effect.Effect<axe.AxeResults, AccessibilityError> =>
    Effect.filterOrFail(
        check(context, options),
        ({ violations }) => violations.length === 0,
        ({ violations }) => AccessibilityError.make({ reason: { _tag: 'Violations', violations }, message: `Accessibility violations:\n${formatViolations(violations)}` }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Accessibility = { Error: AccessibilityError, tags: WCAG_AA_TAGS, formatViolations, check, assertAccessible } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Accessibility };
