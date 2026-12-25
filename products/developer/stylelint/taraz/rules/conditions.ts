import { isTokenComment, tokenize } from '@csstools/css-tokenizer';
import { Array, HashSet, Option } from 'effect';
import selectorParser from 'postcss-selector-parser';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [VALUES] ------------------------------------------------------------------------

const STATES = new Map([
    ['open', { pseudo: ':open', elements: new Set(['details', 'dialog']) }],
    ['required', { pseudo: ':required', elements: new Set(['select', 'textarea']) }],
]);

// --- [COMPOSITION] -------------------------------------------------------------------

const conditions = [
    defineRule('no-unmatched-scroll-state', {
        messages: { rejected: 'No element declares "container-type: scroll-state", so this scroll-state() query never matches' },
        options: {},
        check: ({ sheet, registry, found }) => {
            const queries = HashSet.has(registry.containerTypes, 'scroll-state') ? [] : sheet.calls('scroll-state').map(({ value }) => value);
            return [...new Set(queries)]
                .filter(({ node, parts: [first] }) => Nodes.isAt('container')(node) && (Option.isNone(Value.ident(first)) || Value.isIdent('and', 'not', 'or')(first)))
                .map(({ node }) => found('rejected', node));
        },
    }),

    defineRule('prefer-state-pseudo-class', {
        fixable: true,
        messages: { rejected: (attribute: string, pseudo: string) => `Use "${pseudo}" for the equivalent "[${attribute}]" state` },
        options: {},
        check: ({ sheet, found }) => {
            const prefixes = sheet
                .at('namespace')
                .filter(({ params }) => !params.includes('http://www.w3.org/1999/xhtml'))
                .map((atRule) => Value.of(atRule).parts.slice(0, 1))
                .map((first) => (Option.isSome(Value.ident(first[0])) ? Value.canonical(first) : undefined));
            const foreign = new Set<string | true | undefined>(['*', true, ...prefixes]);
            return sheet.rules
                .filter((rule) => rule.selector.includes('[') && !Nodes.guards(rule).some((guard) => Nodes.isAt('supports')(guard) && Value.of(guard).calls.some(Value.isCall('selector'))))
                .flatMap((rule) => {
                    const selector = Selector.of(rule);
                    const parent = Nodes.ancestors(rule).find((node) => node.type === 'rule' || Nodes.isAt('scope')(node));
                    const scope = parent?.type === 'rule' ? Selector.of(parent).subjects : undefined;
                    const authored = Option.getOrUndefined(selector.ast)?.nodes ?? [];
                    const resolved = Option.getOrUndefined(selector.resolved)?.nodes ?? authored;
                    return Array.zip(authored, resolved)
                        .flatMap(([original, branch]) => (Selector.nodes(branch).some((node) => selectorParser.isTag(node) && foreign.has(node.namespace)) ? [] : Selector.nodes(original)))
                        .flatMap((node) => {
                            const attribute = selectorParser.isAttribute(node) && node.operator === undefined && typeof node.namespace !== 'string' ? node.attribute.toLowerCase() : '';
                            const raw = node.toString().trim();
                            const span = { start: node.sourceIndex, end: node.sourceIndex + raw.length };
                            const comments = tokenize({ css: raw })
                                .filter(isTokenComment)
                                .map((token) => token[1]);
                            return Array.fromNullishOr(STATES.get(attribute))
                                .filter(({ elements }) => Selector.elements(node, scope)?.isSubsetOf(elements) === true && selector.text.slice(span.start, span.end) === raw)
                                .map(({ pseudo }) => found('rejected', selector.at(span, [{ ...span, text: [pseudo, ...comments].join('') }]), attribute, pseudo));
                        });
                });
        },
    }),
];

// --- [EXPORTS] -----------------------------------------------------------------------

export { conditions };
