import type { Frame, Page } from '@playwright/test';
import axe from 'axe-core';
import { Formatter, Schema } from 'effect';
import { Accessibility } from '#/web/accessibility';

// --- [MODELS] --------------------------------------------------------------------------

const decodeResults = Schema.decodeUnknownPromise(Schema.Struct({ violations: Schema.Array(Schema.Struct({ id: Schema.String, nodes: Schema.Array(Schema.Struct({ target: Schema.Array(Schema.Unknown) })) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const accessibilityViolations = (target: Page | Frame, { exclude = [], rules = {} }: { readonly exclude?: axe.SelectorList; readonly rules?: axe.RunOptions['rules'] } = {}) =>
    target
        .evaluate(axe.source)
        .then(() => target.evaluate(`axe.run(${Formatter.formatJson({ exclude })}, ${Formatter.formatJson({ runOnly: { type: 'tag', values: Accessibility.tags }, rules })})`))
        .then(decodeResults)
        .then(({ violations }) => violations);

// --- [EXPORTS] -------------------------------------------------------------------------

export { accessibilityViolations };
