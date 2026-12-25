import type { ESTree } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Nodes } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import type { Captures } from '#/ast/templates';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const OPPOSITE: Partial<Record<ESTree.BinaryOperator, string>> = { '==': '!=', '!=': '==', '===': '!==', '!==': '===' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const operands = (node: ESTree.Node): readonly ESTree.Node[] => {
    const held = Nodes.unwrap(node);
    return held.type === 'LogicalExpression' && held.operator === '??' ? [held.left, held.right].flatMap(operands) : [held];
};

const isAbsent = (program: Program, node: ESTree.Node): boolean => program.isGlobal(node, 'undefined') || (node.type === 'Literal' && node.raw === 'null');

const isBranch = (program: Program, node: ESTree.Node): boolean => node.type === 'ConditionalExpression' && [node.consequent, node.alternate].some((arm) => isAbsent(program, arm)) && (node.test.type !== 'BinaryExpression' || [node.test.left, node.test.right].every((side) => !isAbsent(program, side)));

const opposite = (program: Program, test: ESTree.Expression) => {
    const text = test.type === 'BinaryExpression' ? OPPOSITE[test.operator] : undefined;
    const operator = test.type === 'BinaryExpression' ? program.source.getFirstTokenBetween(test.left, test.right, ({ value }) => value === test.operator) : null;
    return operator === null || text === undefined ? undefined : Edits.apply(program, test, [{ range: operator.range, text }]);
};

const isHeld = ({ $input, $test }: Captures, program: Program, node: ESTree.Node): boolean => {
    const definition = $test?.type === 'Identifier' ? program.definition($test) : undefined;
    const isBound = definition !== undefined && definition.type !== 'ImportBinding' && definition.node.range[0] < node.range[0] && program.isFixed($test);
    const isFresh = !program.is(Nodes.head(node), { Array: ['filter'] }) || ($input !== undefined && program.isArray($input, 'fresh'));
    return isFresh && (isBound || $test === undefined || ($test.type === 'Literal' && typeof $test.value === 'boolean'));
};

const areNames = ({ $input, $test }: Captures): boolean => [$input, $test].every((operand) => operand?.type === 'Identifier');

// --- [COMPOSITION] ---------------------------------------------------------------------

const conditions = defineRules(import.meta.url, {
    'no-coalesced-branch': {
        type: 'problem',
        description: 'Report a choice among several values written as ternaries joined by `??`',
        messages: { joined: 'A branch taken with a nullish value falls through to the next ternary. Choose once, from a table read by key or a match on the value the tests read' },
        check: {
            'LogicalExpression[operator="??"]': (node: ESTree.LogicalExpression, program) => {
                const { parent } = Nodes.outer(node);
                return (parent?.type !== 'LogicalExpression' || parent.operator !== '??') && operands(node).filter((operand) => isBranch(program, operand)).length > 1 && { node, messageId: 'joined' };
            },
        },
    },
    'no-empty-object-spread': {
        type: 'suggestion',
        description: 'Omit optional properties without allocating an empty fallback object',
        messages: { empty: { fix: 'Spread the condition and its value with &&, or select the optional fields from their owner. Preserve absent keys' } },
        check: {
            'ObjectExpression > SpreadElement[argument.type="ConditionalExpression"]': (node: ESTree.SpreadElement & { readonly argument: ESTree.ConditionalExpression }, program) => {
                const { test, consequent, alternate } = node.argument;
                const [holds, inverts] = [alternate, consequent].map((arm) => Nodes.as(arm, 'ObjectExpression')?.properties.length === 0);
                const $test = holds === true ? test : opposite(program, test);
                return (holds === true || inverts === true) && { node, messageId: 'empty', to: $test !== undefined && Nodes.isBoolean(test) ? Edits.to(program, node.argument, '$test && $fields', { $test, $fields: holds === true ? consequent : alternate }) : undefined };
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
                when: ({ $effect }, program, node) => {
                    const { parent } = program.result(node);
                    return $effect?.type === 'Identifier' && parent?.type === 'YieldExpression' && parent.delegate && parent.parent.type === 'ExpressionStatement';
                },
            },
            ...Object.entries({
                'Array.filter($input, $predicate)': '$test ? $input : []',
                'Option.filter($input, $predicate)': '$test ? $input : Option.none()',
                'Option.liftPredicate($input, $predicate)': '$test ? Option.some($input) : Option.none()',
                'Result.liftPredicate($input, $predicate, $orFail)': undefined,
            }).flatMap(([from, to]) => {
                const when = (...held: Parameters<typeof isHeld>): boolean => from.includes('.liftPredicate') || isHeld(...held);
                const row = (predicate: string) => ({ messageId: 'ignored' as const, from: from.replace('$predicate', predicate), when });
                return [...['() => $test', 'Function.constant($test)'].map(row).flatMap((lifted) => [...(to === undefined ? [] : [{ ...lifted, to, when: (...held: Parameters<typeof isHeld>) => areNames(held[0]) && when(...held) }]), lifted]), ...['Function.constFalse', 'Function.constTrue'].map(row)];
            }),
        ],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { conditions };
