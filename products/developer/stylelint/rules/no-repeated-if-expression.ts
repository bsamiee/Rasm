import { Array, Effect, Option, Record, Schema } from 'effect';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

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
    compile: (options) => options,
    check: ({ sheet, options }) =>
        Map.groupBy(sheet.declarations, (decl) => decl.parent)
            .values()
            .flatMap((block) =>
                Record.toEntries(
                    Array.groupBy(
                        block.flatMap((decl) =>
                            Array.dedupe(
                                Value.collect(Value.of(decl), (node) => (Value.isCall('if')(node) ? { emit: Value.branches(node) } : {})).flatMap(({ condition }) =>
                                    Array.match(Value.significant(condition), {
                                        onEmpty: Array.empty,
                                        onNonEmpty: ([head, ...rest]) => (rest.length === 0 && Option.contains(Value.ident(head), 'else') ? [] : [Value.text(condition)]),
                                    }),
                                ),
                            ).map((condition) => ({ condition, decl })),
                        ),
                        ({ condition }) => condition,
                    ),
                ),
            )
            .filter(([, uses]) => uses.length >= options.threshold)
            .map(([condition, uses]) => ({ node: Array.headNonEmpty(uses).decl, message: 'rejected' as const, args: [uses.length, condition] as const })),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRepeatedIfExpression };
