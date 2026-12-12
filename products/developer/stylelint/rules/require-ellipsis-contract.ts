import { isTokenNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenIdent } from '@csstools/css-tokenizer';
import { Array, Option, Schema } from 'effect';
import { type Container, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEXT_OVERFLOW_PROP = /^text-overflow$/iu;
const ELLIPSIS_IDENT = /^ellipsis$/iu;
const OVERFLOW_PROP = /^overflow(?:-inline)?$/iu;
const HIDDEN_OR_CLIP = /^(?:hidden|clip)$/iu;
const WRAP_PROPS = ['white-space', 'text-wrap', 'text-wrap-mode'] as const;
const NOWRAP_IDENT = /^nowrap$/iu;
const CLAMP_PROP = /^(?:-webkit-)?line-clamp$/iu;
const NO_CLAMP_VALUE = /^(?:none|initial|inherit|unset|revert|revert-layer)$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireEllipsisContract = defineRule({
    name: 'rasm/require-ellipsis-contract',
    messages: {
        rejected: (missing: string) => `"text-overflow: ellipsis" requires ${missing} to truncate text`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/text-overflow' },
    primary: Schema.Literal(true),
    secondary: {},
    prepare: () => ({}),
    check: ({ root }) =>
        Sheet.index(root)
            .declarations.filter((decl) => TEXT_OVERFLOW_PROP.test(decl.prop) && ELLIPSIS_IDENT.test(decl.value) && Values.parseDecl(decl).some((item) => isTokenNode(item) && isTokenIdent(item.value) && ELLIPSIS_IDENT.test(item.value[4].value)))
            .flatMap((decl) => {
                const ancestors = Sheet.ancestors(decl);
                const ownRuleIndex = ancestors.findIndex((node) => node instanceof Rule);
                const ownContainers = (ownRuleIndex === -1 ? ancestors.slice(0, 1) : ancestors.slice(0, ownRuleIndex + 1)).filter((node): node is Container => 'nodes' in node && Array.isArray(node.nodes));
                const wrapContainers = [...ownContainers, ...ancestors.slice(ownRuleIndex === -1 ? 1 : ownRuleIndex + 1).filter((node): node is Rule => node instanceof Rule)];

                const hasOverflow = ownContainers.some((container) =>
                    Sheet.ruleDeclarations(container).some((entry) => {
                        const first = OVERFLOW_PROP.test(entry.prop) ? Values.parseDecl(entry).find((item) => !isWhiteSpaceOrCommentNode(item)) : undefined;
                        return first !== undefined && isTokenNode(first) && isTokenIdent(first.value) && HIDDEN_OR_CLIP.test(first.value[4].value);
                    }),
                );

                const hasNoWrap =
                    WRAP_PROPS.some((prop) =>
                        Array.findFirst(wrapContainers, (container) => Option.fromNullishOr(Sheet.ruleDeclarations(container).findLast((entry) => entry.prop.toLowerCase() === prop))).pipe(
                            Option.exists((entry) => Values.parseDecl(entry).some((item) => isTokenNode(item) && isTokenIdent(item.value) && NOWRAP_IDENT.test(item.value[4].value))),
                        ),
                    ) || wrapContainers.some((container) => Sheet.ruleDeclarations(container).some((entry) => CLAMP_PROP.test(entry.prop) && !NO_CLAMP_VALUE.test(entry.value.trim())));

                const missing = [...(hasOverflow ? [] : ['overflow/overflow-inline (hidden or clip)']), ...(hasNoWrap ? [] : ['white-space/text-wrap nowrap or line-clamp'])].join(' and ');

                return missing.length === 0 ? [] : [{ node: decl, message: 'rejected' as const, args: [missing] as const }];
            }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireEllipsisContract };
