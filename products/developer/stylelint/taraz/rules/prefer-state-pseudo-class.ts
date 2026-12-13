import { Array, Function, Match, Option } from 'effect';
import { Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STATES: ReadonlyMap<string, { readonly pseudo: string; readonly elements: ReadonlySet<string> }> = new Map([
    ['open', { pseudo: ':open', elements: new Set(['details', 'dialog']) }],
    ['required', { pseudo: ':required', elements: new Set(['select', 'textarea']) }],
]);
const MATCHES = new Set([':is', ':where']);
const SAME_ELEMENT = new Set([':is', ':where', ':not']);
const isNamespace = Sheet.at('namespace');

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
    Match.when(selectorParser.isTag, (tag) => () => Option.some(new Set([tag.qualifiedName(tag.value).toLowerCase()]))),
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferStatePseudoClass = LintRule.make({
    name: 'prefer-state-pseudo-class',
    fixable: true,
    messages: {
        rejected: (attribute: string, pseudo: string) => `Unexpected "[${attribute}]"; "${pseudo}" states the element state`,
    },
    options: {},
    compile: Function.constVoid,
    check: ({ sheet }) =>
        sheet.atRules.some((rule) => isNamespace(rule) && !Option.exists(Array.head(Value.significant(Value.of(rule))), (node) => Option.isSome(Value.ident(node))))
            ? []
            : sheet.rules.flatMap((rule) =>
                  Option.match(Selector.parse(rule), {
                      onNone: Array.empty,
                      onSome: (ast) => {
                          const candidates = Selector.nodes(ast).flatMap((node) =>
                              selectorParser.isAttribute(node) && node.operator === undefined && node.qualifiedAttribute === node.attribute
                                  ? Option.fromUndefinedOr(STATES.get(node.attribute.toLowerCase())).pipe(
                                        Option.map((state) => ({ attribute: node, state })),
                                        Option.toArray,
                                    )
                                  : [],
                          );
                          return Array.match(candidates, {
                              onEmpty: Array.empty,
                              onNonEmpty: (found) => {
                                  const scope = Array.findFirst(Sheet.ancestors(rule), (node) => node instanceof Rule || Sheet.at('scope')(node)).pipe(
                                      Option.filter((node) => node instanceof Rule),
                                      Option.flatMap(Selector.resolve),
                                      Option.flatMap((outer) => alternatives(outer.nodes, Option.none())),
                                  );
                                  return found
                                      .toSorted((left, right) => right.attribute.sourceIndex - left.attribute.sourceIndex)
                                      .flatMap(({ attribute, state: { elements, pseudo } }) => {
                                          const start = attribute.sourceIndex;
                                          const end = start + attribute.toString().trim().length;
                                          return Option.exists(element(attribute, scope), (allowed) => allowed.size > 0 && allowed.isSubsetOf(elements))
                                              ? [
                                                    {
                                                        node: rule,
                                                        message: 'rejected' as const,
                                                        args: [attribute.attribute, pseudo] as const,
                                                        ...(rule.raws.selector === undefined && {
                                                            span: { start, end },
                                                            fix: () => rule.assign({ selector: `${rule.selector.slice(0, start)}${pseudo}${rule.selector.slice(end)}` }),
                                                        }),
                                                    },
                                                ]
                                              : [];
                                      });
                              },
                          });
                      },
                  }),
              ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferStatePseudoClass };
