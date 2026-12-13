import { type ComponentValue, isFunctionNode } from '@csstools/css-parser-algorithms';
import { Array, Effect, Option, pipe, Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONDITIONAL = /(?:if\(|\\)/iu;
const TESTS = new Set(['media', 'style', 'supports']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isIf = Value.isCall('if');

const conditions = (nodes: readonly ComponentValue[]): readonly string[] =>
    Value.collect(nodes, (node) =>
        isIf(node)
            ? pipe(
                  Array.span(Value.branches(node), ({ condition }) => {
                      const parts = Value.significant(condition);
                      const [head] = parts;
                      return head === undefined || parts.length !== 1 || !Option.contains(Value.ident(head), 'else');
                  }),
                  ([guards, [fallback]]) => ({
                      recurse: false,
                      emit: [
                          ...guards.flatMap(({ condition, value }) => {
                              const parts = Value.significant(condition);
                              const [test] = parts;
                              const name = parts.length === 1 && isFunctionNode(test) ? test.getName().toLowerCase() : '';
                              const text = isFunctionNode(test) && TESTS.has(name) ? `${name}(${Value.text(test.value)})` : Value.text(condition);
                              return [...(text.length > 0 ? [text] : []), ...conditions(condition), ...conditions(value)];
                          }),
                          ...conditions(fallback?.value ?? []),
                      ],
                  }),
              )
            : {},
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRepeatedIfExpression = LintRule.make(import.meta.url, {
    messages: {
        rejected: (count: number, condition: string) => `Repeated if(${condition}: ...) across ${count} declarations in the same rule; consolidate into a single @media block or toggled custom property`,
    },
    options: {
        threshold: Schema.Int.check(Schema.isGreaterThanOrEqualTo(2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(3))),
    },
    check: ({ sheet, options }) =>
        Map.groupBy(
            sheet.declarations.values().filter(({ value }) => CONDITIONAL.test(value)),
            (decl) => decl.parent,
        )
            .values()
            .filter((block) => block.length >= options.threshold)
            .flatMap((block) =>
                Map.groupBy(
                    block.values().flatMap((decl) => new Set(conditions(Value.of(decl))).values().map((condition) => ({ condition, decl }))),
                    ({ condition }) => condition,
                ).entries(),
            )
            .flatMap(([condition, uses]) => {
                const [first] = uses;
                const count = new Set(uses.values().map(({ decl }) => Option.getOrElse(Sheet.customProperty(decl), () => decl.prop.toLowerCase()))).size;
                return first !== undefined && count >= options.threshold ? [{ node: first.decl, message: 'rejected' as const, args: [count, condition] as const }] : [];
            }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRepeatedIfExpression };
