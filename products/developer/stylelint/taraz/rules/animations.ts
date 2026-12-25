import { Array, Option } from 'effect';
import { Nodes } from '#/ast/nodes';
import { Stylesheet } from '#/ast/stylesheet';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [COMPOSITION] -------------------------------------------------------------------

const animations = [
    defineRule('no-discrete-starting-style', {
        messages: { rejected: (property: string) => `The transition of "${property}" lacks allow-discrete, so the element shows or hides at once and this @starting-style never plays` },
        options: {},
        check: ({ sheet, found }) =>
            sheet.at('starting-style').flatMap((atRule) => {
                const targets = Option.match(Nodes.owner(atRule), { onSome: Array.of, onNone: () => (atRule.nodes ?? []).filter((child) => child.type === 'rule') });
                const declarations = [...new Set(targets.flatMap((rule) => sheet.related(rule).element))].flatMap(Nodes.declarations);
                const discrete = Stylesheet.transitions(declarations)
                    .flatMap(({ tokens, isDiscrete }) => (isDiscrete ? [] : Array.getSomes(tokens.map(Value.ident))))
                    .find((name) => name === 'display' || name === 'overlay' || name === 'content-visibility');
                return discrete === undefined ? [] : [found('rejected', atRule, discrete)];
            }),
    }),
];

// --- [EXPORTS] -----------------------------------------------------------------------

export { animations };
