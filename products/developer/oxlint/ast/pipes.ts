import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';

// --- [TYPES] ---------------------------------------------------------------------------

type Step = { readonly node: ESTree.Node; readonly callee: ESTree.Node; readonly subject: ESTree.Node | undefined; readonly rest: readonly ESTree.Node[] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const chain = (sourceCode: SourceCode, node: ESTree.Node | null): readonly ESTree.Node[] => {
    if (node?.type !== 'CallExpression') {
        return [];
    }
    if (Members.is(sourceCode, node.callee, { Function: ['pipe'] })) {
        return node.arguments;
    }
    return node.callee.type === 'MemberExpression' && Nodes.key(node.callee) === 'pipe' ? [node.callee.object, ...node.arguments] : [];
};

const step = (node: ESTree.Node, subject: ESTree.Node): Step => (node.type === 'CallExpression' ? { node, callee: node.callee, subject, rest: node.arguments } : { node, callee: node, subject, rest: [] });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pipes = {
    applied: (sourceCode: SourceCode, callee: ESTree.Node): Step | undefined => {
        const node = callee.parent?.type === 'CallExpression' && callee.parent.callee === callee ? callee.parent : callee;
        const steps = chain(sourceCode, node.parent);
        const position = steps.indexOf(node);
        const subject = steps[position - 1];
        if (position > 0 && subject !== undefined) {
            return step(node, subject);
        }
        return node.type === 'CallExpression' ? { node, callee, subject: node.arguments[0], rest: node.arguments.slice(1) } : undefined;
    },
    next: (sourceCode: SourceCode, node: ESTree.Node): Step | undefined => {
        const { parent } = node;
        const steps = chain(sourceCode, parent?.type === 'MemberExpression' && parent.object === node ? parent.parent : parent);
        const following = steps[steps.indexOf(node) + 1];
        if (steps.includes(node) && following !== undefined) {
            return step(following, node);
        }
        if (steps.includes(node) && parent !== null) {
            return Pipes.next(sourceCode, parent);
        }
        return parent?.type === 'CallExpression' && parent.arguments[0] === node ? { node: parent, callee: parent.callee, subject: node, rest: parent.arguments.slice(1) } : undefined;
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pipes };
