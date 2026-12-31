import { isFunctionNode } from '@csstools/css-parser-algorithms';
import { isTokenComma, isTokenComment, isTokenDelim, isTokenURL, tokenize } from '@csstools/css-tokenizer';
import { Array, Predicate } from 'effect';
import type { Declaration } from 'postcss';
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasScrollState = (decl: Declaration): boolean => {
    const { parts } = Value.of(decl);
    const types = Nodes.property(decl) === 'container-type' ? parts : (Value.split(parts, (token) => isTokenDelim(token) && token[4].value === '/')[1] ?? []);
    return parts.some(Value.isSubstitution) || parts.some(Value.isIdent('inherit', 'revert', 'revert-layer', 'revert-rule')) || types.some(Value.isIdent('scroll-state'));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const conditions = [
    defineRule('no-unmatched-scroll-state', {
        messages: { rejected: 'No scroll-state() container in this sheet or its references. Set container-type: scroll-state on the queried ancestor or include its stylesheet in referenceFiles' },
        check: ({ sheet, sheets, report }) => {
            const queries = sheet.at('container').filter((rule) =>
                Value.split(Value.of(rule).nodes, isTokenComma).some((query) => {
                    const [first] = Value.significant(query);
                    return (Value.ident(first) === undefined || Value.isIdent('not')(first)) && Value.within(query, isFunctionNode).some(Value.isCall('scroll-state'));
                }),
            );
            return queries.length > 0 && !sheets.some((entry) => entry.declared('container', 'container-type').some(hasScrollState)) ? queries.map((rule) => report('rejected', rule)) : [];
        },
    }),

    defineRule('prefer-state-pseudo-class', {
        fixable: true,
        messages: { rejected: (attribute: string, pseudo: string) => `Use "${pseudo}" for the equivalent "[${attribute}]" state` },
        check: ({ sheet, report }) => {
            const prefixes = sheet.at('namespace').flatMap((atRule) => {
                const { parts } = Value.of(atRule);
                const uri = parts.at(-1);
                const address = Value.isCall('url')(uri) ? Value.significant(uri.value)[0] : uri;
                const name = Value.nameOf(address) ?? Value.token(address, isTokenURL)?.[4].value;
                return name === 'http://www.w3.org/1999/xhtml' ? [] : [parts.length === 2 ? Value.nameOf(parts[0]) : undefined];
            });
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
