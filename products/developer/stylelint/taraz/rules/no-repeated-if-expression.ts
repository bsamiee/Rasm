import { isFunctionNode } from '@csstools/css-parser-algorithms';
import { Array, Effect, Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TESTS = new Set(['media', 'style', 'supports']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRepeatedIfExpression = LintRule.make(import.meta.url, {
    messages: {
        rejected: (count: number, condition: string) => `Repeated if(${condition}: ...) across ${count} properties in one block. Reuse one custom property for the test and retain branch order and fallbacks`,
    },
    options: {
        threshold: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(3))),
    },
    check: ({ sheet, options, found }) =>
        Map.groupBy(new Set(sheet.calls('if').flatMap(({ value: { node } }) => (node.type === 'decl' ? [node] : []))), ({ parent }) => parent)
            .values()
            .filter(({ length }) => length >= options.threshold)
            .flatMap((block) =>
                Map.groupBy(
                    block.flatMap((decl) =>
                        Value.calls(Value.of(decl).nodes)
                            .filter(Value.isCall('if'))
                            .flatMap((call) =>
                                Array.takeWhile(Value.branches(call), (branch) => Value.text(branch.condition).toLowerCase() !== 'else').flatMap(({ condition: nodes }) => {
                                    const [test, ...rest] = Value.significant(nodes);
                                    const name = Value.callee(test) ?? '';
                                    const condition = rest.length === 0 && isFunctionNode(test) && TESTS.has(name) ? `${name}(${Value.text(test.value)})` : Value.text(nodes);
                                    const cyclic = Value.reads(nodes, { kind: 'style', property: (read) => [read.name] }).includes(Sheet.property(decl));
                                    return condition.length > 0 && !cyclic ? [{ condition, decl }] : [];
                                }),
                            ),
                    ),
                    ({ condition }) => condition,
                ),
            )
            .flatMap(([condition, uses]) => {
                const count = new Set(uses.map(({ decl }) => Sheet.property(decl))).size;
                return count >= options.threshold ? uses.slice(0, 1).map(({ decl }) => found('rejected', decl, count, condition)) : [];
            }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRepeatedIfExpression };
