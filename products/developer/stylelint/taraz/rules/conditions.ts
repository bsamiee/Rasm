import { isTokenComment, tokenize } from '@csstools/css-tokenizer';
import { Array, Predicate } from 'effect';
import selectorParser from 'postcss-selector-parser';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [VALUES] --------------------------------------------------------------------------

const STATES = new Map([
    ['open', { pseudo: ':open', elements: new Set(['details', 'dialog']) }],
    ['required', { pseudo: ':required', elements: new Set(['select', 'textarea']) }],
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const conditions = [
    defineRule('no-unmatched-scroll-state', {
        messages: { rejected: 'No element declares "container-type: scroll-state", so this scroll-state() query never matches' },
        options: {},
        check: ({ sheet, sheets, report }) => {
            const queries = new Set(sheet.calls('scroll-state').map(({ value }) => value));
            const unnamedQueries = [...queries].filter(({ node, parts: [first] }) => Nodes.isAt('container')(node) && (Value.ident(first) === undefined || Value.isIdent('and', 'not', 'or')(first)));
            const isDeclared = unnamedQueries.length > 0 && sheets.some((entry) => entry.declared('container', 'container-type').some((decl) => Value.of(decl).idents.has('scroll-state')));
            return isDeclared ? [] : unnamedQueries.map(({ node }) => report('rejected', node));
        },
    }),

    defineRule('prefer-state-pseudo-class', {
        fixable: true,
        messages: { rejected: (attribute: string, pseudo: string) => `Use "${pseudo}" for the equivalent "[${attribute}]" state` },
        options: {},
        check: ({ sheet, report }) => {
            const prefixes = sheet
                .at('namespace')
                .filter(({ params }) => !params.includes('http://www.w3.org/1999/xhtml'))
                .map((atRule) => Value.of(atRule).parts.slice(0, 1))
                .map((first) => (Value.ident(first[0]) === undefined ? undefined : Value.canonical(first)));
            const foreignPrefixes = new Set<string | true | undefined>(['*', true, ...prefixes]);
            return sheet.rules
                .filter((rule) => rule.selector.includes('[') && !Nodes.guards(rule).some((guard) => Nodes.isAt('supports')(guard) && Value.of(guard).calls.some(Value.isCall('selector'))))
                .flatMap((rule) => {
                    const selector = Selector.of(rule);
                    const parent = Nodes.ancestors(rule).find((node) => Nodes.isRule(node) || Nodes.isAt('scope')(node));
                    const scope = Nodes.isRule(parent) ? Selector.of(parent).subjects : undefined;
                    const ownBranches = selector.ast?.nodes ?? [];
                    return Array.zip(ownBranches, selector.resolved?.nodes ?? ownBranches)
                        .filter(([, branch]) => !Selector.nodes(branch).some((node) => selectorParser.isTag(node) && foreignPrefixes.has(node.namespace)))
                        .flatMap(([original]) => Selector.nodes(original))
                        .filter((node) => selectorParser.isAttribute(node))
                        .flatMap((node) => {
                            const attribute = node.attribute.toLowerCase();
                            const state = node.operator === undefined && !Predicate.isString(node.namespace) ? STATES.get(attribute) : undefined;
                            const raw = String(node).trim();
                            const span = { start: node.sourceIndex, end: node.sourceIndex + raw.length };
                            const comments = tokenize({ css: raw }).flatMap((token) => (isTokenComment(token) ? [token[1]] : []));
                            const isEqual = state !== undefined && Selector.elements(node, scope)?.isSubsetOf(state.elements) === true && selector.text.slice(span.start, span.end) === raw;
                            return isEqual ? [report('rejected', selector.at(span, [{ ...span, text: [state.pseudo, ...comments].join('') }]), attribute, state.pseudo)] : [];
                        });
                });
        },
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { conditions };
