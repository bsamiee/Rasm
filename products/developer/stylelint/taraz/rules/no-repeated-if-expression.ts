import { type ComponentValue, isFunctionNode } from '@csstools/css-parser-algorithms';
import { Effect, Option, Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TESTS = new Set(['media', 'style', 'supports']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const label = (condition: readonly ComponentValue[]): string => {
    const [test, ...rest] = Value.significant(condition);
    const name = Value.callee(test) ?? '';
    return rest.length === 0 && isFunctionNode(test) && TESTS.has(name) ? `${name}(${Value.text(test.value)})` : Value.text(condition);
};

const isFallback = ({ condition }: { readonly condition: readonly ComponentValue[] }): boolean => {
    const [head, ...rest] = Value.significant(condition);
    return rest.length === 0 && Option.contains(Value.ident(head), 'else');
};

const conditions = (nodes: readonly ComponentValue[], target: string): readonly string[] =>
    Value.calls(nodes)
        .filter(Value.isCall('if'))
        .flatMap((call) => {
            const branches = Value.branches(call);
            const end = branches.findIndex(isFallback);
            return (end === -1 ? branches : branches.slice(0, end)).flatMap(({ condition }) => {
                const text = label(condition);
                return text.length > 0 && !Value.reads(condition, { kind: 'style', property: ({ name }) => [name] }).includes(target) ? [text] : [];
            });
        });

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
                    block.flatMap((decl) => conditions(Value.of(decl).nodes, Sheet.property(decl)).map((condition) => ({ condition, decl }))),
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
