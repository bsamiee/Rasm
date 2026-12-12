import { color } from '@csstools/css-color-parser';
import { type ComponentValue, isFunctionNode, isTokenNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { type CSSToken, isTokenIdent } from '@csstools/css-tokenizer';
import { isMediaFeature, isMediaFeaturePlain, isMediaInParens, isMediaQueryWithoutType, parseFromTokens } from '@csstools/media-query-list-parser';
import { Array, Option, Record, Schema } from 'effect';
import { AtRule, Declaration, Rule } from 'postcss';
import type { PostcssResult } from 'stylelint';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCHEME_HINT = /prefers-color-scheme/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseStandaloneColorScheme = (tokens: CSSToken[]): Option.Option<'light' | 'dark'> => {
    const queries = parseFromTokens(tokens);
    const [query] = queries;
    const feature = queries.length === 1 && query !== undefined && isMediaQueryWithoutType(query) && isMediaInParens(query.media.media) && isMediaFeature(query.media.media.media) && isMediaFeaturePlain(query.media.media.media.feature) ? query.media.media.media.feature : undefined;
    const rawValue = feature !== undefined && /^prefers-color-scheme$/iu.test(feature.getName()) ? feature.value.toString().trim().toLowerCase() : '';
    return rawValue === 'light' || rawValue === 'dark' ? Option.some(rawValue) : Option.none();
};

const isColorProperty = (prop: string, result: PostcssResult): boolean =>
    (prop === 'color' || prop === 'fill' || prop === 'stroke' || prop.endsWith('-color')) &&
    Option.match(Values.lexer(result), {
        onNone: () => true,
        onSome: (lexer) => lexer.matchProperty(prop, 'rgb(0 0 0)').error === null,
    });

const isSingleVar = (nodes: readonly ComponentValue[]): boolean => {
    const significant = nodes.filter((item) => !isWhiteSpaceOrCommentNode(item));
    const [only] = significant;
    return significant.length === 1 && only !== undefined && isFunctionNode(only) && /^var$/iu.test(only.getName());
};

const isColorNodes = (nodes: readonly ComponentValue[], rawText: string, result: PostcssResult): boolean => {
    const significant = nodes.filter((item) => !isWhiteSpaceOrCommentNode(item));
    const [only] = significant;
    const directColor = significant.length === 1 && only !== undefined && color(only) !== false;
    return directColor || (rawText.length > 0 && Values.lexer(result).pipe(Option.exists((lexer) => lexer.matchType('color', rawText).error === null)));
};

const schemeEntries = (atRule: AtRule): readonly { readonly rule: Rule; readonly decl: Declaration }[] =>
    (atRule.nodes ?? []).flatMap((child) => {
        const fromRule = child instanceof Rule ? Sheet.ruleDeclarations(child).map((decl) => ({ rule: child, decl })) : [];
        const fromDecl = child instanceof Declaration && atRule.parent instanceof Rule ? [{ rule: atRule.parent, decl: child }] : [];
        return [...fromRule, ...fromDecl];
    });

const indexRuleProps = (pairs: readonly { readonly rule: Rule; readonly decl: Declaration }[]): ReadonlyMap<string, ReadonlySet<string>> =>
    new Map(Record.toEntries(Array.groupBy(pairs, ({ rule }) => Sheet.canonicalSelector(rule))).map(([selector, entries]) => [selector, new Set(entries.map(({ decl }) => decl.prop.toLowerCase()))] as const));

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferLightDark = defineRule({
    name: 'rasm/prefer-light-dark',
    messages: {
        rejectedMedia: (scheme: string) => `Pure color overrides inside "@media (prefers-color-scheme: ${scheme})" can collapse into light-dark(<light>, <dark>)`,
        rejectedInline: (prop: string) => `Inline if(media(prefers-color-scheme: ...)) color branch on "${prop}" can collapse into light-dark(<light>, <dark>)`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/color_value/light-dark' },
    primary: Schema.Literal(true),
    secondary: {
        mode: Schema.optionalKey(Schema.Literals(['block-only', 'any'])),
    },
    prepare: (_primary, secondary) => ({
        mode: secondary.mode ?? 'block-only',
    }),
    check: ({ root, result, config }) => {
        const sheet = Sheet.index(root);
        const mediaAtRules = sheet.atRules.filter((atRule) => /^media$/iu.test(atRule.name) && SCHEME_HINT.test(atRule.params)).flatMap((atRule) => Option.toArray(parseStandaloneColorScheme(Values.tokenize(atRule.params)).pipe(Option.map((scheme) => ({ atRule, scheme })))));

        const schemeMediaSet = new Set(mediaAtRules.map(({ atRule }) => atRule));
        const baseProps =
            mediaAtRules.length === 0 ? new Map<string, ReadonlySet<string>>() : indexRuleProps(sheet.declarations.flatMap((decl) => (decl.parent instanceof Rule && !Sheet.ancestors(decl).some((ancestor) => ancestor instanceof AtRule && schemeMediaSet.has(ancestor)) ? [{ rule: decl.parent, decl }] : [])));
        const schemeProps = new Map<'light' | 'dark', ReadonlyMap<string, ReadonlySet<string>>>(mediaAtRules.length === 0 ? [] : (['light', 'dark'] as const).map((target) => [target, indexRuleProps(mediaAtRules.filter(({ scheme }) => scheme === target).flatMap(({ atRule }) => schemeEntries(atRule)))]));

        const mediaFindings = mediaAtRules.flatMap(({ atRule, scheme }) => {
            const entries = (atRule.nodes ?? []).some((child) => child instanceof AtRule) ? [] : schemeEntries(atRule);
            const oppositeProps = schemeProps.get(scheme === 'dark' ? 'light' : 'dark');
            const collapsible = entries.filter(({ rule, decl }) => {
                const prop = decl.prop.toLowerCase();
                const trimmed = decl.value.trim();
                const parsed = Values.parseDecl(decl);
                const isColorDecl = isColorProperty(prop, result) ? isColorNodes(parsed, trimmed, result) || isSingleVar(parsed) : (prop === 'background' || prop.startsWith('--')) && isColorNodes(parsed, trimmed, result);
                const selector = Sheet.canonicalSelector(rule);
                return isColorDecl && ((baseProps.get(selector)?.has(prop) ?? false) || (oppositeProps?.get(selector)?.has(prop) ?? false));
            });
            const blockTarget: readonly (AtRule | Declaration)[] = entries.length > 0 && collapsible.length === entries.length ? [atRule] : [];
            const targets = config.mode === 'block-only' ? blockTarget : collapsible.map(({ decl }) => decl);
            return targets.map((node) => ({ node, message: 'rejectedMedia' as const, args: [scheme] as const }));
        });

        const inlineFindings = sheet.declarations
            .filter((decl) => SCHEME_HINT.test(decl.value) && /if\(/iu.test(decl.value))
            .flatMap((declaration) => {
                const offset = Values.declarationOffset(declaration);
                const pureColorProp = isColorProperty(declaration.prop.toLowerCase(), result);
                const branchValid = (nodes: readonly ComponentValue[]): boolean => {
                    const text = nodes
                        .map((part) => part.toString())
                        .join('')
                        .trim();
                    return isColorNodes(nodes, text, result) || (pureColorProp && isSingleVar(nodes));
                };
                return Values.collect(Values.parseDecl(declaration), (node) => {
                    const clauses = isFunctionNode(node) && /^if$/iu.test(node.getName()) ? Values.ifClauses(node) : [];
                    const [first, second] = clauses;
                    const secondCond = second?.condition.filter((item) => !isWhiteSpaceOrCommentNode(item)) ?? [];
                    const [elseNode] = secondCond;
                    const isElse = clauses.length === 2 && secondCond.length === 1 && elseNode !== undefined && isTokenNode(elseNode) && isTokenIdent(elseNode.value) && /^else$/iu.test(elseNode.value[4].value);
                    const firstCond = isElse ? (first?.condition.filter((item) => !isWhiteSpaceOrCommentNode(item)) ?? []) : [];
                    const [mediaNode] = firstCond;
                    const mediaScheme = firstCond.length === 1 && mediaNode !== undefined && isFunctionNode(mediaNode) && /^media$/iu.test(mediaNode.getName()) ? parseStandaloneColorScheme(Values.parenTokens(mediaNode)) : Option.none();
                    return Option.isSome(mediaScheme) && first !== undefined && second !== undefined && branchValid(first.value) && branchValid(second.value) ? { emit: [Values.span(node)], recurse: false } : {};
                }).map((span) => ({ node: declaration, message: 'rejectedInline' as const, args: [declaration.prop] as const, span: { start: offset + span.start, end: offset + span.end } }));
            });

        return [...mediaFindings, ...inlineFindings];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferLightDark };
