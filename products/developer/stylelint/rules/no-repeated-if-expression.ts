import { ComponentValueType, isFunctionNode } from '@csstools/css-parser-algorithms';
import { Schema } from 'effect';
import { type Declaration, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const IF_HINT = /if\(/iu;
const ELSE_COND = /^else$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRepeatedIfExpression = defineRule({
    name: 'rasm/no-repeated-if-expression',
    messages: {
        rejected: (count: number, condition: string) => `Repeated if(${condition}: ...) across ${count} declarations in the same rule; consolidate into a single @media block or toggled custom property`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/if' },
    primary: Schema.Literal(true),
    secondary: {
        threshold: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(2))),
    },
    prepare: (_primary, secondary) => ({ threshold: secondary.threshold ?? 3 }),
    check: ({ root, config }) => {
        const hits = Sheet.index(root)
            .declarations.filter((decl): decl is Declaration & { readonly parent: Rule } => decl.parent instanceof Rule && IF_HINT.test(decl.value))
            .flatMap((decl) => {
                const ifNodes = Values.collect(Values.parseDecl(decl), (node) => (isFunctionNode(node) && /^if$/iu.test(node.getName()) ? { emit: [node] } : {}));
                const conditions = new Set(
                    ifNodes
                        .flatMap(Values.ifClauses)
                        .map(({ condition }) =>
                            condition
                                .filter((part) => part.type !== ComponentValueType.Comment)
                                .map((part) => part.toString())
                                .join('')
                                .replaceAll(/\s+/gu, ' ')
                                .trim(),
                        )
                        .filter((text) => text.length > 0 && !ELSE_COND.test(text)),
                );
                return [...conditions].map((condition) => ({ rule: decl.parent, condition, decl }));
            });

        return [...Map.groupBy(hits, ({ rule }) => rule).values()].flatMap((ruleHits) =>
            ruleHits.length < config.threshold
                ? []
                : [...Map.groupBy(ruleHits, ({ condition }) => condition).entries()].flatMap(([condition, group]) => {
                      const [first] = group;
                      return group.length >= config.threshold && first !== undefined ? [{ node: first.decl, message: 'rejected' as const, args: [group.length, condition] as const }] : [];
                  }),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRepeatedIfExpression };
