import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import type { Captures } from '#/ast/templates';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isHeld = ({ $input, $test }: Captures, sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const variable = $test?.type === 'Identifier' ? Scopes.resolve(sourceCode, $test) : undefined;
    const definition = Scopes.definition(variable);
    const isBound = definition !== undefined && definition.type !== 'ImportBinding' && definition.node.range[0] < node.range[0] && Scopes.isFixed(variable);
    const isFresh = !Members.is(sourceCode, Nodes.head(node), { Array: ['filter'] }) || ($input !== undefined && Scopes.array(sourceCode, $input, 'fresh'));
    return isFresh && (isBound || $test === undefined || ($test.type === 'Literal' && typeof $test.value === 'boolean'));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const conditions = Rule.family(import.meta.url, {
    'no-empty-object-spread': {
        type: 'suggestion',
        description: 'Omit optional properties without allocating an empty fallback object',
        messages: { empty: { fix: 'Spread the condition and its value with &&, or select the optional fields from their owner. Preserve absent keys' } },
        check: {
            'ObjectExpression > SpreadElement[argument.type="ConditionalExpression"]': (node: ESTree.SpreadElement & { readonly argument: ESTree.ConditionalExpression }, { sourceCode }) => {
                const { test, consequent, alternate } = node.argument;
                const [holds, inverts] = [alternate, consequent].map((arm) => arm.type === 'ObjectExpression' && arm.properties.length === 0);
                const $test = holds === true ? test : Edits.apply(sourceCode, test, Edits.negate(sourceCode, test, { truth: Nodes.isBoolean(test) && test.type === 'UnaryExpression' && Nodes.isBoolean(test.argument) }));
                return holds === true || inverts === true ? [{ node, messageId: 'empty', to: Nodes.isBoolean(test) ? Edits.to(sourceCode, node.argument, '$test && $fields', { $test, $fields: holds === true ? consequent : alternate }) : undefined }] : [];
            },
        },
    },
    'no-lifted-condition': {
        type: 'suggestion',
        description: 'Report an already-held condition lifted solely to decide whether to run an effect or keep a value',
        messages: {
            when: { fix: '`{{test}}` already decides whether to run this effect. Choose the effect or `Effect.void` directly' },
            ignored: { fix: 'The predicate returns the same condition for every input. Choose on that condition directly, preserving evaluation of the input' },
        },
        templates: [
            {
                messageId: 'when',
                from: 'Effect.when($effect, Effect.succeed($test))',
                to: '$test ? $effect : Effect.void',
                when: ({ $effect }, sourceCode, node) => {
                    const { parent } = Pipes.result(sourceCode, node);
                    return $effect?.type === 'Identifier' && parent?.type === 'YieldExpression' && parent.delegate && parent.parent.type === 'ExpressionStatement';
                },
            },
            ...Object.entries({
                'Array.filter($input, $predicate)': '$test ? $input : []',
                'Option.filter($input, $predicate)': '$test ? $input : Option.none()',
                'Option.liftPredicate($input, $predicate)': '$test ? Option.some($input) : Option.none()',
                'Result.liftPredicate($input, $predicate, $orFail)': undefined,
            }).flatMap(([from, to]) => [
                ...['() => $test', 'Function.constant($test)'].flatMap((test) => {
                    const lifted = { messageId: 'ignored' as const, from: from.replace('$predicate', test), when: isHeld };
                    return [...(to === undefined ? [] : [{ ...lifted, to, when: (...held: Parameters<typeof isHeld>) => [held[0]['$input'], held[0]['$test']].every((operand) => operand?.type === 'Identifier') && isHeld(...held) }]), lifted];
                }),
                ...['Function.constFalse', 'Function.constTrue'].map((test) => ({ messageId: 'ignored' as const, from: from.replace('$predicate', test), when: isHeld })),
            ]),
        ],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { conditions };
