import type { ESTree } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import { Template } from '#/ast/template';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const OPPOSITE: Partial<Record<ESTree.BinaryOperator, string>> = { '==': '!=', '!=': '==', '===': '!==', '!==': '===' };

// --- [TYPES] ---------------------------------------------------------------------------

type Group = ESTree.LogicalExpression & { readonly operator: '&&' | '||' };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BRANCHES]

const operands = (node: ESTree.Node): readonly ESTree.Node[] => {
    const operand = Node.unwrap(node);
    return operand.type === 'LogicalExpression' && operand.operator === '??' ? [operand.left, operand.right].flatMap(operands) : [operand];
};

const isAbsent = (program: Program, node: ESTree.Node): boolean => program.isGlobal(node, 'undefined') || (node.type === 'Literal' && node.raw === 'null');
const isBranch = (program: Program, node: ESTree.Node): boolean => node.type === 'ConditionalExpression' && [node.consequent, node.alternate].some((arm) => isAbsent(program, arm)) && (node.test.type !== 'BinaryExpression' || [node.test.left, node.test.right].every((side) => !isAbsent(program, side)));

// --- [NEGATIONS]

const isNot = (node: ESTree.Node | null): node is ESTree.UnaryExpression => node?.type === 'UnaryExpression' && node.operator === '!';
const isGroup = (node: ESTree.Node | null): node is Group => node?.type === 'LogicalExpression' && node.operator !== '??';

const opposite = (program: Program, test: ESTree.Expression) => {
    const text = test.type === 'BinaryExpression' ? OPPOSITE[test.operator] : undefined;
    const operator = test.type === 'BinaryExpression' ? program.source.getFirstTokenBetween(test.left, test.right, ({ value }) => value === test.operator) : null;
    return operator === null || text === undefined ? undefined : Edits.apply(program, test, [{ range: operator.range, text }]);
};

const testsTruth = (node: ESTree.Node): boolean => {
    const { parent } = node;
    const isTest = Node.is('ConditionalExpression', 'DoWhileStatement', 'ForStatement', 'IfStatement', 'WhileStatement')(parent) && parent.test === node;
    return isTest || isNot(parent) || ((isGroup(parent) || parent?.type === 'ConditionalExpression') && testsTruth(parent));
};

const negations = (node: ESTree.Node): number => {
    const own = isNot(node) ? 1 + negations(node.argument) : Number(node.type === 'BinaryExpression' && node.operator.startsWith('!='));
    return isGroup(node) ? negations(node.left) + negations(node.right) : own;
};

const inverse = (
    program: Program,
    node: ESTree.Expression,
    isTruth: boolean,
    { label = '$', chain }: { readonly label?: string; readonly chain?: Group['operator'] } = {},
): { readonly text: string; readonly pieces: Parameters<Template['write']>[2]; readonly negations: number; readonly operator?: Group['operator'] } => {
    const bare = isNot(node) && (isTruth || Node.isBoolean(node.argument)) ? node.argument : undefined;
    const piece = bare ?? opposite(program, node) ?? node;
    const count = negations(node);
    const whole = { text: piece === node ? `!${label}` : label, pieces: { [label]: piece }, negations: piece === node ? count + 1 : Math.abs(count - 1) };
    const group = isGroup(node) ? node : undefined;
    const operator = group?.operator === '&&' ? '||' : '&&';
    const sides = group === undefined ? [] : [group.left, group.right].map((side, position) => inverse(program, side, isTruth, { label: `${label}${position}`, chain: group.operator }));
    const parts = {
        text: sides.map((side) => (side.operator === undefined || side.operator === operator ? side.text : `(${side.text})`)).join(` ${operator} `),
        pieces: Object.fromEntries(sides.flatMap(({ pieces }) => Object.entries(pieces))),
        negations: sides.reduce((total, side) => total + side.negations, 0),
        operator,
    } as const;
    return group !== undefined && (group.operator === chain || parts.negations < whole.negations) ? parts : whole;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const conditions = defineRules(import.meta.url, {
    'no-coalesced-branch': {
        type: 'problem',
        description: 'Report a choice among several values written as ternaries joined by `??`',
        messages: { joined: 'A branch taken with a nullish value falls through to the next ternary. Choose once, from a table read by key or a match on the value the tests read' },
        check: {
            'LogicalExpression[operator="??"]': (node: ESTree.LogicalExpression, program) => {
                const { parent } = Node.outer(node);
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
                const [holds, inverts] = [alternate, consequent].map((arm) => Node.as(arm, 'ObjectExpression')?.properties.length === 0);
                const { text, pieces, operator } = holds === true ? { text: '$test', pieces: { $test: test }, operator: undefined } : inverse(program, test, false);
                const $fields = holds === true ? consequent : alternate;
                return (holds === true || inverts === true) && { node, messageId: 'empty', to: Node.isBoolean(test) ? Template.of(`${operator === '||' ? `(${text})` : text} && $fields`).write(program, node.argument, { ...pieces, $fields }) : undefined };
            },
        },
    },
    'no-negated-group': {
        type: 'suggestion',
        description: 'Report `!` over a group whose parts read with fewer negations on their own',
        messages: { negated: { fix: 'This group takes fewer negations once `!` goes to its parts. Negate each part, and swap `&&` with `||`' } },
        check: {
            'UnaryExpression[operator="!"][argument.type="LogicalExpression"]': (node: ESTree.UnaryExpression, program) => {
                const { argument, parent } = node;
                const parts = inverse(program, argument, testsTruth(node));
                return !isNot(parent) && parts.negations < negations(node) && { node, messageId: 'negated', to: parts.text, captures: parts.pieces };
            },
        },
    },
    'no-lifted-condition': {
        type: 'suggestion',
        description: 'Report an already-held condition lifted solely to decide whether to run an effect or keep a value',
        messages: { when: { fix: '`{{test}}` already decides whether to run this effect. Choose the effect or `Effect.void` directly' }, ignored: { fix: 'The predicate never reads its input. Choose on its condition directly, preserving evaluation of the input' } },
        templates: [
            { messageId: 'when', from: 'Effect.when($effect, Effect.succeed($test))', to: '$test ? $effect : Effect.void' },
            ...Object.entries({
                'Array.filter($input, $predicate)': '$test ? $input : []',
                'Option.filter($input, $predicate)': '$test ? $input : Option.none()',
                'Option.liftPredicate($input, $predicate)': '$test ? Option.some($input) : Option.none()',
                'Result.liftPredicate($input, $predicate, $orFail)': undefined,
            }).flatMap(([from, to]) => ['() => $test', 'Function.constant($test)', 'Function.constFalse', 'Function.constTrue'].map((predicate) => ({ messageId: 'ignored' as const, from: from.replace('$predicate', predicate), to }))),
        ],
        rewrite: ({ $effect, $input, $test }, program, node, { messageId, to }) => {
            const { parent } = program.result(node);
            const isRun = $effect?.type === 'Identifier' && parent?.type === 'YieldExpression' && parent.delegate && parent.parent.type === 'ExpressionStatement';
            const callee = program.construction(node)?.callee;
            const definition = $test?.type === 'Identifier' ? program.definition($test) : undefined;
            const isBound = definition !== undefined && definition.type !== 'ImportBinding' && definition.node.range[0] < node.range[0] && program.isFixed($test);
            const isSettled = isBound || $test === undefined || ($test.type === 'Literal' && typeof $test.value === 'boolean');
            const isFresh = !program.is(callee, { Array: ['filter'] }) || ($input !== undefined && program.isArray($input, 'fresh'));
            const isMet = messageId === 'when' ? isRun : program.is(callee, { Option: ['liftPredicate'], Result: ['liftPredicate'] }) || (isFresh && isSettled);
            const text = messageId === 'when' || ($input?.type === 'Identifier' && $test?.type === 'Identifier') ? to : undefined;
            return isMet ? text : false;
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { conditions };
