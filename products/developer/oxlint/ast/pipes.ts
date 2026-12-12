import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';

// --- [OPERATIONS] ----------------------------------------------------------------------

const chain = (sourceCode: SourceCode, node: ESTree.Node | null): readonly ESTree.Node[] => {
    const isCall = node?.type === 'CallExpression';
    const methodChain = isCall && node.callee.type === 'MemberExpression' && Nodes.key(node.callee) === 'pipe' ? [node.callee.object, ...node.arguments] : [];
    return isCall && Members.is(sourceCode, node.callee, { Function: ['pipe'] }) ? node.arguments : methodChain;
};

const step = (node: ESTree.Node, subject: ESTree.Node): { readonly node: ESTree.Node; readonly callee: ESTree.Node; readonly subject: ESTree.Node | undefined; readonly rest: readonly ESTree.Node[] } =>
    node.type === 'CallExpression' ? { node, callee: node.callee, subject, rest: node.arguments } : { node, callee: node, subject, rest: [] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pipes = {
    applied: (sourceCode: SourceCode, callee: ESTree.Node): { readonly node: ESTree.Node; readonly callee: ESTree.Node; readonly subject: ESTree.Node | undefined; readonly rest: readonly ESTree.Node[] } | undefined => {
        const node = callee.parent?.type === 'CallExpression' && callee.parent.callee === callee ? callee.parent : callee;
        const steps = chain(sourceCode, node.parent);
        const position = steps.indexOf(node);
        const subject = steps[position - 1];
        const direct = node.type === 'CallExpression' ? { node, callee, subject: node.arguments[0], rest: node.arguments.slice(1) } : undefined;
        return position > 0 && subject !== undefined ? step(node, subject) : direct;
    },
    next: (sourceCode: SourceCode, node: ESTree.Node): { readonly node: ESTree.Node; readonly callee: ESTree.Node; readonly subject: ESTree.Node | undefined; readonly rest: readonly ESTree.Node[] } | undefined => {
        const { parent } = node;
        const holder = parent?.type === 'MemberExpression' && parent.object === node ? parent.parent : parent;
        const steps = chain(sourceCode, holder);
        const inChain = steps.includes(node);
        const following = steps[steps.indexOf(node) + 1];
        const direct = parent?.type === 'CallExpression' && parent.arguments[0] === node ? { node: parent, callee: parent.callee, subject: node, rest: parent.arguments.slice(1) } : undefined;
        const chained = inChain && following === undefined && parent !== null ? Pipes.next(sourceCode, parent) : direct;
        return inChain && following !== undefined ? step(following, node) : chained;
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pipes };
