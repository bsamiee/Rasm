import { type ComponentValue, isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { type CSSToken, isTokenDimension, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Filter, Option, Predicate, pipe, Record } from 'effect';
import type { Declaration, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INSET_PROPS = new Set(['inset-inline', 'inset-inline-start', 'inset-inline-end']);
const INSET_KEYWORDS = new Set(['auto', 'initial', 'inherit', 'unset', 'revert', 'revert-layer']);
const INLINE_EDGE = /inline-(?:start|end)$/iu;
const TRANSLATE_FUNCTIONS = new Set(['translate', 'translatex', 'translate3d']);
const TRANSLATIONS: Record.ReadonlyRecord<string, (decl: Declaration) => readonly { readonly nodes: readonly ComponentValue[]; readonly at: ComponentValue }[]> = {
    translate: (decl) =>
        Array.head(Value.significant(Value.of(decl))).pipe(
            Option.map((node) => ({ nodes: [node], at: node })),
            Option.toArray,
        ),
    transform: (decl) =>
        Value.collect(Value.of(decl), (node) =>
            isFunctionNode(node) && TRANSLATE_FUNCTIONS.has(node.getName().toLowerCase())
                ? {
                      emit: Array.head(Value.args(node)).pipe(
                          Option.map((nodes) => ({ nodes, at: node })),
                          Option.toArray,
                      ),
                      recurse: false,
                  }
                : {},
        ),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const shifts = (nodes: readonly ComponentValue[], test: (token: CSSToken) => boolean): boolean => Value.collect(nodes, (node) => (isTokenNode(node) && test(node.value) ? { emit: [node], recurse: false } : {})).length > 0;

const INTENTS = [
    {
        holds: (rule: Rule): boolean => Option.exists(Selector.resolve(rule), (ast) => Selector.nodes(ast).some((node) => (selectorParser.isAttribute(node) || selectorParser.isClassName(node)) && Predicate.isString(node.value) && INLINE_EDGE.test(node.value))),
        moves: (nodes: readonly ComponentValue[], reads: ReturnType<typeof Value.reads>): boolean => reads.length > 0 || shifts(nodes, (token) => (isTokenDimension(token) || isTokenPercentage(token)) && token[4].value !== 0),
    },
    {
        holds: (rule: Rule): boolean => Sheet.declarations(rule).some((decl) => INSET_PROPS.has(decl.prop.toLowerCase()) && Value.significant(Value.of(decl)).some((node) => !Option.exists(Value.ident(node), (ident) => INSET_KEYWORDS.has(ident)))),
        moves: (nodes: readonly ComponentValue[]): boolean => shifts(nodes, (token) => isTokenPercentage(token) && token[4].value !== 0),
    },
] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLogicalPhysicalTranslate = LintRule.make({
    name: 'no-logical-physical-translate',
    url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/CSS_logical_properties_and_values',
    messages: {
        rejected: (selector: string, translation: string) => `Rule "${selector}" pairs logical inline placement with horizontal translation "${translation}", which ignores writing direction; add a :dir() override or a var() sign set under :dir()`,
    },
    options: {},
    compile: (options) => options,
    check: ({ sheet, resolved }) =>
        pipe(
            sheet.rules.filter((rule) => Option.isSome(Selector.direction(rule)) && Sheet.declarations(rule).some((decl) => Record.has(TRANSLATIONS, decl.prop.toLowerCase()))),
            (overrides) => ({
                covered: new Set(overrides.flatMap((rule) => Sheet.related(rule).element)),
                bases: new Set(
                    Array.filterMap(
                        overrides,
                        Filter.fromPredicateOption((rule: Rule) => Selector.family(rule, (node) => (selectorParser.isPseudo(node) && node.value.toLowerCase() === ':dir' ? Option.some({ wildcard: '', variant: node.toString() }) : Option.none())).pipe(Option.map(({ family }) => family))),
                    ),
                ),
            }),
            ({ covered, bases }) =>
                sheet.rules
                    .filter((rule) => !covered.has(rule) && Option.isNone(Selector.direction(rule)) && !bases.has(Selector.canonical(rule)))
                    .flatMap((rule) =>
                        Option.match(
                            Array.findFirst(INTENTS, (intent) => intent.holds(rule)),
                            {
                                onNone: Array.empty,
                                onSome: (intent) =>
                                    Sheet.declarations(rule).flatMap((decl) =>
                                        (TRANSLATIONS[decl.prop.toLowerCase()]?.(decl) ?? [])
                                            .filter(({ nodes }) => pipe(Value.reads(nodes, { kind: 'var', guarded: true }), (reads) => intent.moves(nodes, reads) && !reads.some(({ name }) => resolved.isDirectionProperty(name))))
                                            .map(({ at }) => ({ node: decl, message: 'rejected' as const, args: [rule.selector, at.toString()] as const, span: Value.at(decl, Value.span(at)) })),
                                    ),
                            },
                        ),
                    ),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLogicalPhysicalTranslate };
