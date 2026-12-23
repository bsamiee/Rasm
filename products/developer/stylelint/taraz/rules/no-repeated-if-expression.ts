import { isFunctionNode } from '@csstools/css-parser-algorithms';
import { Array, Effect, Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [VALUES] --------------------------------------------------------------------------

const TESTS = new Set(['media', 'style', 'supports']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRepeatedIfExpression = LintRule.make(import.meta.url, {
    messages: { rejected: (count: number, condition: string) => `Repeated if(${condition}: ...) across ${count} properties in one block. Reuse one custom property for the test and retain branch order and fallbacks` },
    options: { threshold: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(3))) },
    check: ({ sheet, options, found }) =>
        Map.groupBy(
            sheet.calls('if').flatMap(({ value: { node }, call }) => (node.type === 'decl' ? [{ decl: node, call }] : [])),
            ({ decl }) => decl.parent,
        )
            .values()
            .filter((block) => new Set(block.map(({ decl }) => decl)).size >= options.threshold)
            .flatMap((block) =>
                Map.groupBy(
                    block.values().flatMap(({ decl, call }) => {
                        const property = Sheet.property(decl);
                        return Array.takeWhile(Value.branches(call), (branch) => Value.text(branch.condition).toLowerCase() !== 'else').flatMap(({ condition: nodes }) => {
                            const [test, ...rest] = Value.significant(nodes);
                            const name = Value.callee(test);
                            const condition = rest.length === 0 && name !== undefined && TESTS.has(name) && isFunctionNode(test) ? `${name}(${Value.text(test.value)})` : Value.text(nodes);
                            const cyclic = Value.reads(nodes, { kind: 'style', property: (read) => [read.name] }).includes(property);
                            return condition.length > 0 && !cyclic ? [{ condition, decl, property }] : [];
                        });
                    }),
                    ({ condition }) => condition,
                ),
            )
            .flatMap(([condition, uses]) => {
                const count = new Set(uses.map(({ property }) => property)).size;
                return count >= options.threshold ? uses.slice(0, 1).map(({ decl }) => found('rejected', decl, count, condition)) : [];
            }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRepeatedIfExpression };
