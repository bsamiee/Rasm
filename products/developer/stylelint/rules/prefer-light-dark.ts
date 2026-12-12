import { color } from '@csstools/css-color-parser';
import { type ComponentValue, isFunctionNode, isTokenNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { type CSSToken, isTokenIdent } from '@csstools/css-tokenizer';
import { isMediaFeature, isMediaFeaturePlain, isMediaInParens, isMediaQueryWithoutType, parseFromTokens } from '@csstools/media-query-list-parser';
import { Array, Filter, Option, Record, Schema } from 'effect';
import { AtRule, Declaration, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCHEME_HINT = /prefers-color-scheme/iu;
const PAIR_PROP = /^(?<stem>--.+)-(?<scheme>light|dark)$/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseStandaloneColorScheme = (tokens: CSSToken[]): Option.Option<'light' | 'dark'> => {
    const [query, ...rest] = parseFromTokens(tokens);
    const feature = rest.length === 0 && query !== undefined && isMediaQueryWithoutType(query) && isMediaInParens(query.media.media) && isMediaFeature(query.media.media.media) && isMediaFeaturePlain(query.media.media.media.feature) ? query.media.media.media.feature : undefined;
    const rawValue = feature?.getName().toLowerCase() === 'prefers-color-scheme' ? feature.value.toString().trim().toLowerCase() : '';
    return rawValue === 'light' || rawValue === 'dark' ? Option.some(rawValue) : Option.none();
};

const isColorProperty = (prop: string, lexer: ReturnType<typeof Values.lexer>): boolean => (prop === 'color' || prop === 'fill' || prop === 'stroke' || prop.endsWith('-color')) && Option.match(lexer, { onNone: () => true, onSome: (entry) => entry.matchProperty(prop, 'rgb(0 0 0)').error === null });

const isColorValue = (nodes: readonly ComponentValue[], { rawText, lexer, allowVar }: { readonly rawText: string; readonly lexer: ReturnType<typeof Values.lexer>; readonly allowVar: boolean }): boolean => {
    const [only, ...rest] = nodes.filter((item) => !isWhiteSpaceOrCommentNode(item));
    const single = rest.length === 0 && only !== undefined;
    return (single && (color(only) !== false || (allowVar && isFunctionNode(only) && only.getName().toLowerCase() === 'var'))) || (rawText.length > 0 && Option.exists(lexer, (entry) => entry.matchType('color', rawText).error === null));
};

const schemeEntries = (atRule: AtRule): readonly { readonly rule: Rule; readonly decl: Declaration }[] =>
    (atRule.nodes ?? []).flatMap((child) => [...(child instanceof Rule ? Sheet.ruleDeclarations(child).map((decl) => ({ rule: child, decl })) : []), ...(child instanceof Declaration && atRule.parent instanceof Rule ? [{ rule: atRule.parent, decl: child }] : [])]);

const indexRuleProps = (pairs: readonly { readonly rule: Rule; readonly decl: Declaration }[]): ReadonlyMap<string, ReadonlySet<string>> =>
    new Map(Record.toEntries(Array.groupBy(pairs, ({ rule }) => Sheet.canonicalSelector(rule))).map(([selector, entries]) => [selector, new Set(entries.map(({ decl }) => decl.prop.toLowerCase()))] as const));

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferLightDark = defineRule({
    name: 'rasm/prefer-light-dark',
    messages: {
        rejectedMedia: (scheme: string) => `Pure color overrides inside "@media (prefers-color-scheme: ${scheme})" can collapse into light-dark(<light>, <dark>)`,
        rejectedInline: (prop: string) => `Inline if(media(prefers-color-scheme: ...)) color branch on "${prop}" can collapse into light-dark(<light>, <dark>)`,
        rejectedPair: (stem: string) => `Sibling custom properties "${stem}-light" and "${stem}-dark" can collapse into light-dark(<light>, <dark>)`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/color_value/light-dark' },
    primary: Schema.Literal(true),
    secondary: { mode: Schema.optionalKey(Schema.Literals(['block-only', 'any'])) },
    prepare: (_primary, secondary) => ({ mode: secondary.mode ?? 'block-only' }),
    check: ({ root, result, config }) => {
        const sheet = Sheet.index(root);
        const lexer = Values.lexer(result);
        const mediaAtRules = Array.filterMap(
            sheet.atRules,
            Filter.fromPredicateOption((atRule) => (atRule.name.toLowerCase() === 'media' && SCHEME_HINT.test(atRule.params) ? parseStandaloneColorScheme(Values.tokenize(atRule.params)).pipe(Option.map((scheme) => ({ atRule, scheme }))) : Option.none())),
        );
        const schemeMediaSet = new Set(mediaAtRules.map(({ atRule }) => atRule));
        const baseProps =
            mediaAtRules.length === 0 ? new Map<string, ReadonlySet<string>>() : indexRuleProps(sheet.declarations.flatMap((decl) => (decl.parent instanceof Rule && !Sheet.ancestors(decl).some((ancestor) => ancestor instanceof AtRule && schemeMediaSet.has(ancestor)) ? [{ rule: decl.parent, decl }] : [])));
        const schemeProps = new Map<'light' | 'dark', ReadonlyMap<string, ReadonlySet<string>>>(mediaAtRules.length === 0 ? [] : (['light', 'dark'] as const).map((target) => [target, indexRuleProps(mediaAtRules.filter(({ scheme }) => scheme === target).flatMap(({ atRule }) => schemeEntries(atRule)))]));

        const mediaFindings = mediaAtRules.flatMap(({ atRule, scheme }) => {
            const entries = (atRule.nodes ?? []).some((child) => child instanceof AtRule) ? [] : schemeEntries(atRule);
            const oppositeProps = schemeProps.get(scheme === 'dark' ? 'light' : 'dark');
            const collapsible = entries.filter(({ rule, decl }) => {
                const prop = decl.prop.toLowerCase();
                const pureColor = isColorProperty(prop, lexer);
                const selector = Sheet.canonicalSelector(rule);
                return (pureColor || prop === 'background' || prop.startsWith('--')) && isColorValue(Values.parseDecl(decl), { rawText: decl.value.trim(), lexer, allowVar: pureColor }) && ((baseProps.get(selector)?.has(prop) ?? false) || (oppositeProps?.get(selector)?.has(prop) ?? false));
            });
            const blockTarget: readonly (AtRule | Declaration)[] = entries.length > 0 && collapsible.length === entries.length ? [atRule] : [];
            return (config.mode === 'block-only' ? blockTarget : collapsible.map(({ decl }) => decl)).map((node) => ({ node, message: 'rejectedMedia' as const, args: [scheme] as const }));
        });

        const inlineFindings = sheet.declarations
            .filter((decl) => SCHEME_HINT.test(decl.value) && decl.value.toLowerCase().includes('if('))
            .flatMap((declaration) => {
                const offset = Values.declarationOffset(declaration);
                const pureColorProp = isColorProperty(declaration.prop.toLowerCase(), lexer);
                const branchValid = (nodes: readonly ComponentValue[]): boolean =>
                    isColorValue(nodes, {
                        rawText: nodes
                            .map((part) => part.toString())
                            .join('')
                            .trim(),
                        lexer,
                        allowVar: pureColorProp,
                    });
                return Values.collect(Values.parseDecl(declaration), (node) => {
                    const clauses = isFunctionNode(node) && node.getName().toLowerCase() === 'if' ? Values.ifClauses(node) : [];
                    const [first, second] = clauses;
                    const secondCond = second?.condition.filter((item) => !isWhiteSpaceOrCommentNode(item)) ?? [];
                    const [elseNode] = secondCond;
                    const isElse = clauses.length === 2 && secondCond.length === 1 && elseNode !== undefined && isTokenNode(elseNode) && isTokenIdent(elseNode.value) && elseNode.value[4].value.toLowerCase() === 'else';
                    const firstCond = isElse ? (first?.condition.filter((item) => !isWhiteSpaceOrCommentNode(item)) ?? []) : [];
                    const [mediaNode] = firstCond;
                    const mediaScheme = firstCond.length === 1 && mediaNode !== undefined && isFunctionNode(mediaNode) && mediaNode.getName().toLowerCase() === 'media' ? parseStandaloneColorScheme(Values.parenTokens(mediaNode)) : Option.none();
                    return Option.exists(mediaScheme, () => first !== undefined && second !== undefined && branchValid(first.value) && branchValid(second.value)) ? { emit: [Values.span(node)], recurse: false } : {};
                }).map((span) => ({ node: declaration, message: 'rejectedInline' as const, args: [declaration.prop] as const, span: { start: offset + span.start, end: offset + span.end } }));
            });

        const pairFindings = sheet.containers.flatMap((container) =>
            Record.toEntries(
                Array.groupBy(
                    Sheet.ruleDeclarations(container).flatMap((decl) => {
                        const groups = PAIR_PROP.exec(decl.prop)?.groups;
                        return groups?.['stem'] !== undefined && (groups['scheme'] === 'light' || groups['scheme'] === 'dark') ? [{ stem: groups['stem'], scheme: groups['scheme'], decl }] : [];
                    }),
                    ({ stem }) => stem,
                ),
            ).flatMap(([stem, entries]) =>
                Option.match(Option.all({ light: Array.findLast(entries, (entry) => entry.scheme === 'light'), dark: Array.findLast(entries, (entry) => entry.scheme === 'dark') }), {
                    onNone: () => [],
                    onSome: ({ light, dark }) =>
                        isColorValue(Values.parseDecl(light.decl), { rawText: light.decl.value.trim(), lexer, allowVar: true }) && isColorValue(Values.parseDecl(dark.decl), { rawText: dark.decl.value.trim(), lexer, allowVar: true }) ? [{ node: light.decl, message: 'rejectedPair' as const, args: [stem] as const }] : [],
                }),
            ),
        );

        return [...mediaFindings, ...inlineFindings, ...pairFindings];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferLightDark };
