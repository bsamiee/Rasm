import { Array, Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTAINER_AT_RULE = /^container$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUnknownCustomProperties = defineRule({
    name: 'rasm/no-unknown-custom-properties',
    messages: { rejected: (prop: string) => `Unexpected unknown custom property "${prop}"` },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/Using_CSS_custom_properties' },
    primary: Schema.Literal(true),
    secondary: { ignoreProperties: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey) },
    prepare: (_primary, secondary) => ({ ignoreProperty: Values.compileMatcher(secondary.ignoreProperties ?? []) }),
    check: ({ root, result, config }) => {
        const sheet = Sheet.index(root);
        const resolved = Sheet.resolve(root, result.stylelint.referenceRoots);
        return [
            ...sheet.declarations.filter((decl) => decl.value.includes('--')).map((decl) => [decl, Values.varReads(Values.parseDecl(decl)), () => Values.declarationOffset(decl)] as const),
            ...sheet.atRules.filter((atRule) => CONTAINER_AT_RULE.test(atRule.name) && atRule.params.includes('--') && /style\(/iu.test(atRule.params)).map((atRule) => [atRule, Values.styleReads(Values.parse(atRule.params)), () => Values.atRuleParamOffset(atRule)] as const),
        ].flatMap(([node, refs, getOffset]) =>
            Array.match(
                refs.filter((ref) => !resolved.hasCustomProperty(ref.name) && !config.ignoreProperty(ref.name)),
                {
                    onEmpty: () => [],
                    onNonEmpty: (candidates) => {
                        const fnScope = Sheet.functionScope(node);
                        const offset = getOffset();
                        return candidates.filter((ref) => !fnScope.has(ref.name)).map((ref) => ({ node, message: 'rejected' as const, args: [ref.name] as const, span: { start: offset + ref.start, end: offset + ref.end } }));
                    },
                },
            ),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownCustomProperties };
