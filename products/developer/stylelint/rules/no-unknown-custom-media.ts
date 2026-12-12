import type { ComponentValue } from '@csstools/css-parser-algorithms';
import { isMediaConditionList, isMediaFeature, isMediaQueryInvalid, type MediaFeature, type MediaQuery, parse, parseFromTokens } from '@csstools/media-query-list-parser';
import { Array, Match, Predicate, Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [TYPES] ---------------------------------------------------------------------------

type CustomMediaRef = {
    readonly name: string;
    readonly start: number;
    readonly end: number;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const MEDIA_AT_RULE = /^media$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const collectMediaFeatures: (node: unknown) => readonly MediaFeature[] = Match.type<unknown>().pipe(
    Match.when(isMediaFeature, (feature) => [feature]),
    Match.when(isMediaConditionList, (list) => [...collectMediaFeatures(list.leading), ...list.list.flatMap((item) => collectMediaFeatures(item.media))]),
    Match.when(
        (item: unknown): item is { readonly media: unknown } => Predicate.isObject(item) && 'media' in item && item['media'] !== undefined,
        ({ media }) => collectMediaFeatures(media),
    ),
    Match.orElse(Array.empty<MediaFeature>),
);

const extractCustomMediaFromQueries = (queries: readonly MediaQuery[]): readonly CustomMediaRef[] =>
    queries.flatMap((query) =>
        isMediaQueryInvalid(query)
            ? []
            : collectMediaFeatures(query).flatMap((feature) => {
                  const name = feature.getName();
                  const token = feature.getNameToken();
                  return name.startsWith('--') ? [{ name, start: token[2], end: token[3] + 1 }] : [];
              }),
    );

const collectInlineMediaRefs = (nodes: readonly ComponentValue[]): readonly CustomMediaRef[] =>
    Values.collect(nodes, (node) =>
        Values.matchNode(node, {
            onFunction: (fn) =>
                Match.value(fn.getName().toLowerCase()).pipe(
                    Match.when('if', () => ({ emit: Values.ifClauses(fn).flatMap(({ condition, value }) => [...collectInlineMediaRefs(condition), ...collectInlineMediaRefs(value)]), recurse: false })),
                    Match.when('media', () => {
                        const innerTokens = fn.value.flatMap((part) => part.tokens());
                        const direct = extractCustomMediaFromQueries(parseFromTokens(innerTokens));
                        return { emit: direct.length > 0 ? direct : extractCustomMediaFromQueries(parseFromTokens(Values.parenTokens(fn, innerTokens))), recurse: false };
                    }),
                    Match.orElse(() => ({})),
                ),
            onOther: () => ({}),
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUnknownCustomMedia = defineRule({
    name: 'rasm/no-unknown-custom-media',
    messages: {
        rejected: (name: string) => `Unexpected unknown custom media query "${name}"`,
    },
    meta: { url: 'https://drafts.csswg.org/mediaqueries-5/#custom-mq' },
    primary: Schema.Literal(true),
    secondary: {
        ignoreCustomMedia: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey),
    },
    prepare: (_primary, secondary) => ({
        ignoreMedia: Values.compileMatcher(secondary.ignoreCustomMedia ?? []),
    }),
    check: ({ root, result, config }) => {
        const sheet = Sheet.index(root);
        const resolved = Sheet.resolve(root, result.stylelint.referenceRoots);
        const atRuleFindings = sheet.atRules
            .filter((atRule) => MEDIA_AT_RULE.test(atRule.name) && atRule.params.includes('--'))
            .flatMap((atRule) => {
                const offset = Values.atRuleParamOffset(atRule);
                return extractCustomMediaFromQueries(parse(atRule.params))
                    .filter((ref) => !resolved.hasCustomMedia(ref.name) && !config.ignoreMedia(ref.name))
                    .map((ref) => ({ node: atRule, message: 'rejected' as const, args: [ref.name] as const, span: { start: offset + ref.start, end: offset + ref.end } }));
            });
        const declFindings = sheet.declarations
            .filter((decl) => decl.value.includes('--') && /media\(/iu.test(decl.value))
            .flatMap((declaration) => {
                const offset = Values.declarationOffset(declaration);
                return collectInlineMediaRefs(Values.parseDecl(declaration))
                    .filter((ref) => !resolved.hasCustomMedia(ref.name) && !config.ignoreMedia(ref.name))
                    .map((ref) => ({ node: declaration, message: 'rejected' as const, args: [ref.name] as const, span: { start: offset + ref.start, end: offset + ref.end } }));
            });
        return [...atRuleFindings, ...declFindings];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownCustomMedia };
