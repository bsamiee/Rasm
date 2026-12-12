import { Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTAINER_AT_RULE = /^container$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUnknownCustomProperties = defineRule({
    name: 'rasm/no-unknown-custom-properties',
    messages: {
        rejected: (prop: string) => `Unexpected unknown custom property "${prop}"`,
    },
    meta: {
        url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/Using_CSS_custom_properties',
    },
    primary: Schema.Literal(true),
    secondary: {
        ignoreProperties: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey),
    },
    prepare: (_primary, secondary) => ({
        ignoreProperty: Values.compileMatcher(secondary.ignoreProperties ?? []),
    }),
    check: ({ root, result, config }) => {
        const sheet = Sheet.index(root);
        const resolved = Sheet.resolve(root, result.stylelint.referenceRoots);

        const declFindings = sheet.declarations
            .filter((decl) => decl.value.includes('--'))
            .flatMap((declaration) => {
                const candidates = Values.varReads(Values.parseDecl(declaration)).filter((ref) => !resolved.hasCustomProperty(ref.name) && !config.ignoreProperty(ref.name));
                const fnScope = candidates.length === 0 ? new Set<string>() : Sheet.functionScope(declaration);
                const offset = candidates.length === 0 ? 0 : Values.declarationOffset(declaration);
                return candidates
                    .filter((ref) => !fnScope.has(ref.name))
                    .map((ref) => ({
                        node: declaration,
                        message: 'rejected' as const,
                        args: [ref.name] as const,
                        span: { start: offset + ref.start, end: offset + ref.end },
                    }));
            });

        const containerFindings = sheet.atRules
            .filter((atRule) => CONTAINER_AT_RULE.test(atRule.name) && atRule.params.includes('--') && /style\(/iu.test(atRule.params))
            .flatMap((atRule) => {
                const candidates = Values.styleReads(Values.parse(atRule.params)).filter((ref) => !resolved.hasCustomProperty(ref.name) && !config.ignoreProperty(ref.name));
                const fnScope = candidates.length === 0 ? new Set<string>() : Sheet.functionScope(atRule);
                const offset = candidates.length === 0 ? 0 : Values.atRuleParamOffset(atRule);
                return candidates
                    .filter((ref) => !fnScope.has(ref.name))
                    .map((ref) => ({
                        node: atRule,
                        message: 'rejected' as const,
                        args: [ref.name] as const,
                        span: { start: offset + ref.start, end: offset + ref.end },
                    }));
            });

        return [...declFindings, ...containerFindings];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownCustomProperties };
