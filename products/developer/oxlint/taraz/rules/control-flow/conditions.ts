import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import type { Captures } from '#/ast/templates';
import { Rule } from '#/rule';

// --- [VALUES] --------------------------------------------------------------------------

const OPPOSITE: Partial<Record<ESTree.BinaryOperator, string>> = { '==': '!=', '!=': '==', '===': '!==', '!==': '===' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isHeld = ({ $input, $test }: Captures, sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const variable = $test?.type === 'Identifier' ? Scopes.resolve(sourceCode, $test) : undefined;
    const definition = Scopes.definition(variable);
    const isBound = definition !== undefined && definition.type !== 'ImportBinding' && definition.node.range[0] < node.range[0] && Scopes.isFixed(variable);
    const isFresh = !Members.is(sourceCode, Nodes.head(node), { Array: ['filter'] }) || ($input !== undefined && Scopes.array(sourceCode, $input, 'fresh'));
    return isFresh && (isBound || $test === undefined || ($test.type === 'Literal' && typeof $test.value === 'boolean'));
};

const areNames = ({ $input, $test }: Captures): boolean => [$input, $test].every((operand) => operand?.type === 'Identifier');

const opposite = (sourceCode: SourceCode, test: ESTree.Expression) => {
    const operator = test.type === 'BinaryExpression' ? sourceCode.getFirstTokenBetween(test.left, test.right, ({ value }) => value === test.operator) : null;
    const text = test.type === 'BinaryExpression' ? OPPOSITE[test.operator] : undefined;
    return operator === null || text === undefined ? undefined : Edits.apply(sourceCode, test, [{ range: operator.range, text }]);
};

const operands = (node: ESTree.Node): readonly ESTree.Node[] => {
    const held = Nodes.unwrap(node);
    return held.type === 'LogicalExpression' && held.operator === '??' ? [held.left, held.right].flatMap(operands) : [held];
};

const isAbsent = (sourceCode: SourceCode, node: ESTree.Node): boolean => Scopes.isGlobal(sourceCode, node, 'undefined') || (node.type === 'Literal' && node.raw === 'null');

const isBranch = (sourceCode: SourceCode, node: ESTree.Node): boolean => node.type === 'ConditionalExpression' && [node.consequent, node.alternate].some((arm) => isAbsent(sourceCode, arm)) && (node.test.type !== 'BinaryExpression' || [node.test.left, node.test.right].every((side) => !isAbsent(sourceCode, side)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const conditions = Rule.family(import.meta.url, {
    'no-coalesced-branch': {
        type: 'problem',
        description: 'Report a choice among several values written as ternaries joined by `??`',
        messages: { joined: 'A branch taken with a nullish value falls through to the next ternary. Choose once, from a table read by key or a match on the value the tests read' },
        check: {
            'LogicalExpression[operator="??"]': (node: ESTree.LogicalExpression, { sourceCode }) => {
                const { parent } = Nodes.outer(node);
                const isWhole = parent?.type !== 'LogicalExpression' || parent.operator !== '??';
                return isWhole && operands(node).filter((operand) => isBranch(sourceCode, operand)).length > 1 ? [{ node, messageId: 'joined' }] : [];
            },
        },
    },
    'no-empty-object-spread': {
        type: 'suggestion',
        description: 'Omit optional properties without allocating an empty fallback object',
        messages: { empty: { fix: 'Spread the condition and its value with &&, or select the optional fields from their owner. Preserve absent keys' } },
        check: {
            'ObjectExpression > SpreadElement[argument.type="ConditionalExpression"]': (node: ESTree.SpreadElement & { readonly argument: ESTree.ConditionalExpression }, { sourceCode }) => {
                const { test, consequent, alternate } = node.argument;
                const [holds, inverts] = [alternate, consequent].map((arm) => arm.type === 'ObjectExpression' && arm.properties.length === 0);
                const $test = holds === true ? test : opposite(sourceCode, test);
                return holds === true || inverts === true ? [{ node, messageId: 'empty', to: $test !== undefined && Nodes.isBoolean(test) ? Edits.to(sourceCode, node.argument, '$test && $fields', { $test, $fields: holds === true ? consequent : alternate }) : undefined }] : [];
            },
        },
    },
    'no-lifted-condition': {
        type: 'suggestion',
        description: 'Report an already-held condition lifted solely to decide whether to run an effect or keep a value',
        messages: { when: { fix: '`{{test}}` already decides whether to run this effect. Choose the effect or `Effect.void` directly' }, ignored: { fix: 'The predicate never reads its input. Choose on its condition directly, preserving evaluation of the input' } },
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
            }).flatMap(([from, to]) => {
                const isLift = from.includes('.liftPredicate');
                const when = (...held: Parameters<typeof isHeld>): boolean => isLift || isHeld(...held);
                return [
                    ...['() => $test', 'Function.constant($test)'].flatMap((test) => {
                        const lifted = { messageId: 'ignored' as const, from: from.replace('$predicate', test), when };
                        return [...(to === undefined ? [] : [{ ...lifted, to, when: (...held: Parameters<typeof isHeld>) => areNames(held[0]) && when(...held) }]), lifted];
                    }),
                    ...['Function.constFalse', 'Function.constTrue'].map((test) => ({ messageId: 'ignored' as const, from: from.replace('$predicate', test), when })),
                ];
            }),
        ],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { conditions };
