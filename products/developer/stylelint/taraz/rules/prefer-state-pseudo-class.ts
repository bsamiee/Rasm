import { isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenComment, isTokenIdent, isTokenString, isTokenURL, tokenize } from '@csstools/css-tokenizer';
import { Array } from 'effect';
import selectorParser from 'postcss-selector-parser';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STATES = new Map([
    ['open', { pseudo: ':open', elements: new Set(['details', 'dialog']) }],
    ['required', { pseudo: ':required', elements: new Set(['select', 'textarea']) }],
]);
const MATCHES = new Set([':is', ':where']);
const SAME_ELEMENT = new Set([...MATCHES, ':not']);
const HTML = 'http://www.w3.org/1999/xhtml';

// --- [OPERATIONS] ----------------------------------------------------------------------

const elements = (spaces: ReadonlyMap<string, string>, scope: ReadonlySet<string> | undefined) => {
    const meet = (sets: readonly (ReadonlySet<string> | undefined)[]): ReadonlySet<string> | undefined => sets.filter((set) => set !== undefined).reduce<ReadonlySet<string> | undefined>((held, set) => held?.intersection(set) ?? set, undefined);
    const union = (items: readonly selectorParser.Selector[]): ReadonlySet<string> | undefined => {
        const sets = items.map(({ nodes }) => meet(nodes.slice(-1).flatMap(Selector.compound).map(simple)));
        return sets.length > 0 && sets.every((set) => set !== undefined) ? new Set(sets.flatMap((set) => [...set])) : undefined;
    };
    const simple = (node: selectorParser.Node): ReadonlySet<string> | undefined => {
        const tag = selectorParser.isTag(node) && node.namespace !== true && spaces.get(typeof node.namespace === 'string' ? node.namespace : '') === HTML ? new Set([node.value]) : undefined;
        const outer = selectorParser.isNesting(node) ? scope : undefined;
        return tag ?? outer ?? (Selector.isPseudo(node, MATCHES) ? union(node.nodes) : undefined);
    };
    const around = (node: selectorParser.Node): ReadonlySet<string> | undefined => {
        const compound = Selector.compound(node);
        const outer = node.parent?.parent;
        const enclosing = node.parent?.nodes.slice(-1).some((last) => compound.includes(last)) === true && Selector.isPseudo(outer, SAME_ELEMENT) ? around(outer) : undefined;
        return meet([...compound.map(simple), enclosing]);
    };
    return { union, around };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferStatePseudoClass = LintRule.make(import.meta.url, {
    fixable: true,
    messages: {
        rejected: (attribute: string, pseudo: string) => `Use "${pseudo}" for the equivalent "[${attribute}]" state`,
    },
    options: {},
    check: ({ sheet, found }) => {
        const spaces = new Map(
            sheet
                .at('namespace')
                .filter(({ parent }) => parent?.type === 'root')
                .flatMap((atRule) => {
                    const nodes = Value.significant(Value.of(atRule).nodes);
                    const [first] = nodes;
                    const prefix = isTokenNode(first) && isTokenIdent(first.value) ? first.value[4].value : undefined;
                    const [address, ...rest] = prefix === undefined ? nodes : nodes.slice(1);
                    const [literal, ...others] = isFunctionNode(address) && Value.isCall('url')(address) ? Value.significant(address.value) : [address];
                    return rest.length === 0 && others.length === 0 && isTokenNode(literal) && (isTokenString(literal.value) || isTokenURL(literal.value)) ? [[prefix ?? '', literal.value[4].value] as const] : [];
                }),
        );
        return (spaces.values().some((uri) => uri === HTML) ? sheet.rules : [])
            .filter(({ selector }) => selector.includes('['))
            .flatMap((rule) => {
                const selector = Selector.of(rule);
                const parent = Sheet.ancestors(rule).find((node) => node.type === 'rule' || Sheet.isAt('scope')(node));
                const outer = parent?.type === 'rule' ? Array.fromOption(Selector.of(parent).resolved).flatMap(({ nodes }) => nodes) : [];
                const { around } = elements(spaces, elements(spaces, undefined).union(outer));
                return Array.fromOption(selector.ast)
                    .flatMap(Selector.nodes)
                    .flatMap((node) => {
                        const state = selectorParser.isAttribute(node) && node.operator === undefined && typeof node.namespace !== 'string' ? STATES.get(node.attribute) : undefined;
                        const raw = node.toString().trim();
                        const span = { start: node.sourceIndex, end: node.sourceIndex + raw.length };
                        const allowed = state === undefined ? undefined : around(node);
                        const comments = tokenize({ css: raw })
                            .filter(isTokenComment)
                            .map((token) => token[1]);
                        return state !== undefined && selectorParser.isAttribute(node) && allowed !== undefined && allowed.size > 0 && allowed.isSubsetOf(state.elements) && selector.source.slice(span.start, span.end) === raw
                            ? [found('rejected', selector.at(span, [{ ...span, text: [state.pseudo, ...comments].join('') }]), node.attribute, state.pseudo)]
                            : [];
                    });
            });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferStatePseudoClass };
