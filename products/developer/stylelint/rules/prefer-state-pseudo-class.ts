import { Array, Filter, Function, Match, Option } from 'effect';
import { Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STATES: ReadonlyMap<string, { readonly pseudo: string; readonly elements: ReadonlySet<string> }> = new Map([
    ['open', { pseudo: ':open', elements: new Set(['details', 'dialog', 'select']) }],
    ['disabled', { pseudo: ':disabled', elements: new Set(['button', 'input', 'select', 'textarea', 'fieldset', 'optgroup', 'option']) }],
    ['checked', { pseudo: ':checked', elements: new Set(['input', 'option']) }],
    ['required', { pseudo: ':required', elements: new Set(['input', 'select', 'textarea']) }],
]);
const MATCHES = new Set([':is', ':where']);
const SAME_ELEMENT = new Set([':is', ':where', ':not']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const meet = (left: Option.Option<ReadonlySet<string>>, right: Option.Option<ReadonlySet<string>>): Option.Option<ReadonlySet<string>> =>
    Option.all([left, right]).pipe(
        Option.map(([held, other]): ReadonlySet<string> => held.intersection(other)),
        Option.orElse(() => Option.orElse(left, () => right)),
    );

const alternatives = (items: readonly selectorParser.Selector[], scope: Option.Option<ReadonlySet<string>>): Option.Option<ReadonlySet<string>> =>
    Option.all(items.map((item) => Option.fromNullishOr(item.last).pipe(Option.flatMap((last) => names(Selector.compound(last), scope))))).pipe(Option.map((sets): ReadonlySet<string> => new Set(sets.flatMap((set) => [...set]))));

const simple = Match.type<selectorParser.Node>().pipe(
    Match.withReturnType<(scope: Option.Option<ReadonlySet<string>>) => Option.Option<ReadonlySet<string>>>(),
    Match.when(selectorParser.isTag, (tag) => () => Option.some(new Set([tag.value.toLowerCase()]))),
    Match.when(selectorParser.isNesting, () => Function.identity),
    Match.when(
        (node): node is selectorParser.Pseudo => selectorParser.isPseudo(node) && MATCHES.has(node.value.toLowerCase()),
        (pseudo) => (scope) => alternatives(pseudo.nodes, scope),
    ),
    Match.orElse(() => () => Option.none()),
);

const names = (compound: readonly selectorParser.Node[], scope: Option.Option<ReadonlySet<string>>): Option.Option<ReadonlySet<string>> =>
    Array.reduce(
        compound.map((node) => simple(node)(scope)),
        Option.none<ReadonlySet<string>>(),
        meet,
    );

const element = (node: selectorParser.Node, scope: Option.Option<ReadonlySet<string>>): Option.Option<ReadonlySet<string>> => {
    const compound = Selector.compound(node);
    return meet(
        names(compound, scope),
        Option.fromNullishOr(node.parent).pipe(
            Option.filter((selector) => compound.includes(selector.last)),
            Option.flatMap((selector) => Option.fromNullishOr(selector.parent)),
            Option.filter((outer): outer is selectorParser.Pseudo => selectorParser.isPseudo(outer) && SAME_ELEMENT.has(outer.value.toLowerCase())),
            Option.flatMap((outer) => element(outer, scope)),
        ),
    );
};

const nesting = (rule: Rule): Option.Option<ReadonlySet<string>> =>
    Array.findFirst(Sheet.ancestors(rule), (node) => node instanceof Rule || Sheet.at('scope')(node)).pipe(
        Option.filter((node) => node instanceof Rule),
        Option.flatMap(Selector.resolve),
        Option.flatMap((ast) => alternatives(ast.nodes, Option.none())),
    );

const states = (rule: Rule, ast: selectorParser.Root): readonly { readonly attribute: selectorParser.Attribute; readonly pseudo: string }[] =>
    Array.filterMap(
        Selector.nodes(ast),
        Filter.fromPredicateOption((node: selectorParser.Node) =>
            Option.liftPredicate(node, (item): item is selectorParser.Attribute => selectorParser.isAttribute(item) && item.operator === undefined).pipe(
                Option.flatMap((attribute) =>
                    Option.fromUndefinedOr(STATES.get(attribute.attribute.toLowerCase())).pipe(
                        Option.filter(({ elements }) => Option.exists(element(attribute, nesting(rule)), (allowed) => allowed.size > 0 && allowed.isSubsetOf(elements))),
                        Option.map(({ pseudo }) => ({ attribute, pseudo })),
                    ),
                ),
            ),
        ),
    );

const rewrite = (rule: Rule): string =>
    Selector.parse(rule).pipe(
        Option.flatMap((ast) => Array.head(states(rule, ast)).pipe(Option.map(({ attribute, pseudo }) => Selector.replace(ast, attribute, pseudo)))),
        Option.getOrElse(() => rule.selector),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferStatePseudoClass = LintRule.make({
    name: 'prefer-state-pseudo-class',
    url: 'https://html.spec.whatwg.org/multipage/semantics-other.html#selector-open',
    fixable: true,
    messages: {
        rejected: (attribute: string, pseudo: string) => `Unexpected "[${attribute}]"; "${pseudo}" states the element state`,
    },
    options: {},
    compile: Function.constVoid,
    check: ({ sheet }) =>
        sheet.rules.flatMap((rule) =>
            Option.match(Selector.parse(rule), {
                onNone: Array.empty,
                onSome: (ast) =>
                    states(rule, ast).map(({ attribute, pseudo }) => ({
                        node: rule,
                        message: 'rejected' as const,
                        args: [attribute.attribute, pseudo] as const,
                        ...(rule.raws.selector === undefined && { span: { start: attribute.sourceIndex, end: attribute.sourceIndex + attribute.toString().trim().length } }),
                        fix: () => rule.assign({ selector: rewrite(rule) }),
                    })),
            }),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferStatePseudoClass };
