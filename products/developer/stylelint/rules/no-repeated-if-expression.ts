import type { ComponentValue } from '@csstools/css-parser-algorithms';
import { Array, Effect, Function, Option, Schema } from 'effect';
import type { Declaration } from 'postcss';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isFallback = (condition: readonly ComponentValue[]): boolean =>
    Array.match(Value.significant(condition), {
        onEmpty: Function.constTrue,
        onNonEmpty: ([head, ...rest]) => rest.length === 0 && Option.exists(Value.ident(head), (name) => name === 'else'),
    });

const conditions = (decl: Declaration): ReadonlySet<string> =>
    new Set(
        Value.collect(Value.of(decl), (node) => (Value.isCall('if')(node) ? { emit: Value.branches(node) } : {}))
            .filter(({ condition }) => !isFallback(condition))
            .map(({ condition }) => Value.text(condition)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRepeatedIfExpression = LintRule.make({
    name: 'no-repeated-if-expression',
    url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/if',
    messages: {
        rejected: (count: number, condition: string) => `Repeated if(${condition}: ...) across ${count} declarations in the same rule; consolidate into a single @media block or toggled custom property`,
    },
    options: {
        threshold: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(3))),
    },
    compile: ({ threshold }) => threshold,
    check: ({ sheet, options: threshold }) =>
        Map.groupBy(sheet.declarations, (decl) => decl.parent)
            .values()
            .flatMap((block) =>
                Object.entries(Array.groupBy(block.flatMap((decl) => [...conditions(decl)].map((condition) => ({ condition, decl }))), ({ condition }) => condition))
                    .filter(([, uses]) => uses.length >= threshold)
                    .map(([condition, uses]) => ({ node: Array.headNonEmpty(uses).decl, message: 'rejected' as const, args: [uses.length, condition] as const })),
            ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRepeatedIfExpression };
