import { isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenComment, isTokenIdent, isTokenString, isTokenURL, tokenize } from '@csstools/css-tokenizer';
import { Array, Match, Option } from 'effect';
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
const HTML = 'http://www.w3.org/1999/xhtml';

// --- [OPERATIONS] ----------------------------------------------------------------------

const meet = (left: Option.Option<ReadonlySet<string>>, right: Option.Option<ReadonlySet<string>>): Option.Option<ReadonlySet<string>> =>
    Option.all([left, right]).pipe(
        Option.map(([held, other]): ReadonlySet<string> => held.intersection(other)),
        Option.orElse(() => Option.orElse(left, () => right)),
    );

const alternatives = (items: readonly selectorParser.Selector[], scope: Option.Option<ReadonlySet<string>>, namespaces: ReadonlyMap<string, string>): Option.Option<ReadonlySet<string>> =>
    Option.all(items.map((item) => Option.fromNullishOr(item.last).pipe(Option.flatMap((last) => names(Selector.compound(last), scope, namespaces))))).pipe(Option.map((sets): ReadonlySet<string> => new Set(sets.values().flatMap((set) => set.values()))));

const simple = Match.fn((node: selectorParser.Node, _scope: Option.Option<ReadonlySet<string>>, _namespaces: ReadonlyMap<string, string>) => node).pipe(
    Match.withReturnType<Option.Option<ReadonlySet<string>>>(),
    Match.when(selectorParser.isTag, ({ namespace, value }, _node, _scope, namespaces) => (namespace !== true && namespaces.get(typeof namespace === 'string' ? namespace : '') === HTML ? Option.some(new Set([value])) : Option.none())),
    Match.when(selectorParser.isNesting, (_nesting, _node, scope) => scope),
    Match.when(
        (node): node is selectorParser.Pseudo => selectorParser.isPseudo(node) && MATCHES.has(Selector.pseudoName(node)),
        (pseudo, _node, scope, namespaces) => alternatives(pseudo.nodes, scope, namespaces),
    ),
    Match.orElse(() => Option.none<ReadonlySet<string>>()),
);

const names = (compound: readonly selectorParser.Node[], scope: Option.Option<ReadonlySet<string>>, namespaces: ReadonlyMap<string, string>): Option.Option<ReadonlySet<string>> => compound.reduce((allowed, node) => meet(allowed, simple(node, scope, namespaces)), Option.none<ReadonlySet<string>>());

const element = (node: selectorParser.Node, scope: Option.Option<ReadonlySet<string>>, namespaces: ReadonlyMap<string, string>): Option.Option<ReadonlySet<string>> => {
    const compound = Selector.compound(node);
    return meet(
        names(compound, scope, namespaces),
        Option.fromNullishOr(node.parent).pipe(
            Option.filter((selector) => compound.includes(selector.last)),
            Option.flatMap((selector) => Option.fromNullishOr(selector.parent)),
            Option.filter((outer): outer is selectorParser.Pseudo => selectorParser.isPseudo(outer) && SAME_ELEMENT.has(Selector.pseudoName(outer))),
            Option.flatMap((outer) => element(outer, scope, namespaces)),
        ),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferStatePseudoClass = LintRule.make(import.meta.url, {
    fixable: true,
    messages: {
        rejected: (attribute: string, pseudo: string) => `Use "${pseudo}" for the equivalent "[${attribute}]" state`,
    },
    options: {},
    check: ({ sheet }) => {
        const namespaces = new Map(
            sheet.atRules
                .filter((rule) => rule.parent?.type === 'root' && Sheet.at('namespace')(rule))
                .flatMap((rule) => {
                    const nodes = Value.significant(Value.of(rule));
                    const [first, target] = nodes;
                    const prefix = isTokenNode(first) && isTokenIdent(first.value) ? first.value[4].value : undefined;
                    const address = prefix === undefined ? first : target;
                    const body = isFunctionNode(address) && address.getName().toLowerCase() === 'url' ? Value.significant(address.value) : [address];
                    const [literal] = body;
                    return nodes.length === (prefix === undefined ? 1 : 2) && body.length === 1 && isTokenNode(literal) && (isTokenString(literal.value) || isTokenURL(literal.value)) ? [[prefix ?? '', literal.value[4].value] as const] : [];
                }),
        );
        return namespaces.values().some((uri) => uri === HTML)
            ? sheet.rules.flatMap((rule) => {
                  const { source, ast } = Selector.of(rule);
                  return Option.match(ast, {
                      onNone: Array.empty,
                      onSome: (parsed) => {
                          const candidates = Selector.nodes(parsed).flatMap((node) =>
                              selectorParser.isAttribute(node) && node.operator === undefined && typeof node.namespace !== 'string'
                                  ? Option.fromUndefinedOr(STATES.get(node.attribute)).pipe(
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
                                      Option.flatMap((ancestor) => Selector.of(ancestor).resolved),
                                      Option.flatMap((outer) => alternatives(outer.nodes, Option.none(), namespaces)),
                                  );
                                  return found
                                      .toSorted((left, right) => right.attribute.sourceIndex - left.attribute.sourceIndex)
                                      .flatMap(({ attribute, state: { elements, pseudo } }) => {
                                          const start = attribute.sourceIndex;
                                          const raw = attribute.toString().trim();
                                          const end = start + raw.length;
                                          return source.slice(start, end) === raw && Option.exists(element(attribute, scope, namespaces), (allowed) => allowed.size > 0 && allowed.isSubsetOf(elements))
                                              ? [
                                                    {
                                                        node: rule,
                                                        message: 'rejected' as const,
                                                        args: [attribute.attribute, pseudo] as const,
                                                        span: { start, end },
                                                        fix: () => {
                                                            const { selector } = rule.raws;
                                                            const current = selector?.value === rule.selector ? selector.raw : rule.selector;
                                                            const comments = tokenize({ css: raw })
                                                                .filter(isTokenComment)
                                                                .map((token) => token[1])
                                                                .join('');
                                                            rule.assign({ selector: `${current.slice(0, start)}${pseudo}${comments}${current.slice(end)}` });
                                                        },
                                                    },
                                                ]
                                              : [];
                                      });
                              },
                          });
                      },
                  });
              })
            : [];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferStatePseudoClass };
