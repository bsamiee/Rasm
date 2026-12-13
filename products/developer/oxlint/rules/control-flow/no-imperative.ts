import { defineRule, type ESTree, type SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRANSFERS = new Set<ESTree.Node['type']>(['AwaitExpression', 'BreakStatement', 'ContinueStatement', 'ReturnStatement', 'ThrowStatement', 'YieldExpression']);
const MESSAGES = { effect: 'effect', traversal: 'traversal', host: 'value', value: 'value' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const handed = (sourceCode: SourceCode, node: ESTree.Node, within: ReadonlySet<ESTree.Node>): keyof typeof MESSAGES => {
    const { parent } = node;
    const call = parent?.type === 'CallExpression' || parent?.type === 'NewExpression' ? parent : undefined;
    const callee = call?.arguments.some((argument) => argument === node) === true ? call.callee : undefined;
    const table = parent?.type === 'Property' && parent.value === node && parent.parent.type === 'ObjectExpression' ? slot(sourceCode, parent.parent, within) : undefined;
    const arrow = Nodes.isCallable(parent) && parent.body === node ? parent : undefined;
    const returner = parent?.type === 'ReturnStatement' ? Nodes.closest(parent, Nodes.isCallable) : arrow;
    const returned = returner === undefined ? undefined : slot(sourceCode, returner, within);
    const member = (parent?.type === 'MethodDefinition' || parent?.type === 'PropertyDefinition') && parent.value === node ? parent : undefined;
    const owner = member?.parent.parent;
    const isProtocol = member !== undefined && !member.static && member.key.type !== 'PrivateIdentifier' && Nodes.isClass(owner) && (member.computed || owner.superClass !== null || (owner.implements ?? []).length > 0);
    const isAssigned = parent?.type === 'AssignmentExpression' && parent.right === node && parent.left.type === 'MemberExpression';
    const declarator = parent?.type === 'VariableDeclarator' && parent.init === node ? parent : undefined;
    const reads = declarator === undefined ? [] : sourceCode.getDeclaredVariables(declarator).flatMap(({ references }) => references.filter(({ init }) => !init).map(({ identifier }) => slot(sourceCode, identifier, within)));
    const slots = [
        [Members.of(sourceCode, callee) !== undefined || table === 'effect', 'effect'],
        [callee !== undefined && Nodes.key(callee) === 'forEach', 'traversal'],
        [callee !== undefined || table === 'host' || returned === 'host' || isProtocol || isAssigned || (reads.length > 0 && reads.every((read) => read === 'host')), 'host'],
    ] as const;
    return slots.find(([held]) => held)?.[1] ?? 'value';
};
const slot = (sourceCode: SourceCode, node: ESTree.Node, seen: ReadonlySet<ESTree.Node> = new Set()): keyof typeof MESSAGES => (seen.has(node) ? 'value' : handed(sourceCode, node, new Set([...seen, node])));

// --- [COMPOSITION] ---------------------------------------------------------------------

const noImperative = defineRule({
    meta: {
        type: 'suggestion',
        messages: {
            binding: 'Bind with `const` from one expression, state carried across steps is a fold, `Array.mapAccum`, or a `Ref`',
            loop: 'Name the loop by the member doing it: an `Array` or `Iterator` traversal, `Array.mapAccum`, `Effect.forEach`, or a `Stream`',
            value: 'Choose the value with a ternary, `Match`, or a table read by key, and continue a present or failed value with `Option` or `Result` combinators',
            effect: 'Choose the effect with a ternary between two effects (`test ? run : Effect.void`), `Effect.when` for a condition that is itself an effect, or `Effect.filterOrFail`, and continue a present or failed value with `Option` or `Result` combinators',
            traversal: 'Select the items with `filter` or `Array.filterMap` before the traversal, so its callback runs on every item it is given',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const loop = (node: ESTree.Node) => context.report({ node, messageId: 'loop' });
        const isBody = (child: ESTree.Node) => !Nodes.isCallable(child);
        return {
            VariableDeclaration: (node) => {
                if ((node.kind === 'let' || node.kind === 'var') && node.declare !== true && Nodes.closest(node, (ancestor) => ancestor.type === 'TSModuleDeclaration')?.declare !== true) {
                    context.report({ node, messageId: 'binding' });
                }
            },
            IfStatement: (node) => {
                const owner = sourceCode.getScope(node).variableScope.block;
                const isSuspended = Nodes.isCallable(owner) && (owner.generator || owner.async);
                const kind = [[owner.type === 'Program', 'host'] as const, [isSuspended, 'effect'] as const].find(([held]) => held)?.[1] ?? slot(sourceCode, owner);
                const isChained = node.parent.type === 'IfStatement' && node.parent.alternate === node;
                const isHostEffect =
                    kind === 'host' &&
                    node.alternate === null &&
                    !Nodes.has(sourceCode, node.consequent, { matches: ({ type }) => TRANSFERS.has(type), enters: isBody }) &&
                    !Nodes.has(sourceCode, owner, { matches: (held) => held.type === 'ReturnStatement' && held.argument !== null, enters: isBody });
                if (!isChained && !isHostEffect) {
                    context.report({ node, messageId: MESSAGES[kind] });
                }
            },
            ForStatement: loop,
            ForInStatement: loop,
            ForOfStatement: loop,
            WhileStatement: loop,
            DoWhileStatement: loop,
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noImperative };
