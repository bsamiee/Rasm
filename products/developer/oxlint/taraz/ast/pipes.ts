import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';

// --- [TYPES] ---------------------------------------------------------------------------

type Step = { readonly node: ESTree.Node; readonly callee: ESTree.Node; readonly subject: ESTree.Node | undefined; readonly rest: readonly ESTree.Node[] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const step = (node: ESTree.Node, subject: ESTree.Node): Step => (node.type === 'CallExpression' ? { node, callee: node.callee, subject, rest: node.arguments } : { node, callee: node, subject, rest: [] });

const native = (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Step | undefined =>
    node?.type === 'CallExpression' && node.callee.type === 'MemberExpression' && Nodes.key(node.callee) !== 'pipe' && Members.of(sourceCode, node.callee) === undefined ? { node, callee: node.callee, subject: node.callee.object, rest: node.arguments } : undefined;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pipes = {
    steps: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): readonly ESTree.Node[] => {
        const isCall = node?.type === 'CallExpression';
        const method = isCall && node.callee.type === 'MemberExpression' && Nodes.key(node.callee) === 'pipe' ? [node.callee.object, ...node.arguments] : [];
        return isCall && Members.is(sourceCode, node.callee, { Function: ['pipe'] }) ? node.arguments : method;
    },
    result: (sourceCode: SourceCode, node: ESTree.Node): ESTree.Node => (node.parent !== null && Pipes.steps(sourceCode, node.parent).at(-1) === node ? Pipes.result(sourceCode, node.parent) : node),
    applied: (sourceCode: SourceCode, callee: ESTree.Node): Step | undefined => {
        const node = Nodes.call(callee) ?? callee;
        const steps = Pipes.steps(sourceCode, node.parent);
        const subject = steps[steps.indexOf(node) - 1];
        const direct = node.type === 'CallExpression' ? { node, callee, subject: node.arguments[0], rest: node.arguments.slice(1) } : undefined;
        return subject === undefined ? direct : step(node, subject);
    },
    method: (sourceCode: SourceCode, node: ESTree.Node, names: ReadonlySet<string>): Step | undefined => {
        const called = native(sourceCode, node);
        return names.has(Nodes.key(called?.callee) ?? '') ? called : undefined;
    },
    next: (sourceCode: SourceCode, node: ESTree.Node): Step | undefined => {
        const { parent } = node;
        const isObject = parent?.type === 'MemberExpression' && parent.object === node;
        const steps = Pipes.steps(sourceCode, isObject ? parent.parent : parent);
        const position = steps.indexOf(node);
        const following = position === -1 ? undefined : steps[position + 1];
        const method = isObject ? native(sourceCode, Nodes.call(parent)) : undefined;
        const direct = parent?.type === 'CallExpression' && parent.arguments[0] === node ? { node: parent, callee: parent.callee, subject: node, rest: parent.arguments.slice(1) } : method;
        const chained = position !== -1 && following === undefined && parent !== null ? Pipes.next(sourceCode, parent) : direct;
        return following === undefined ? chained : step(following, node);
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pipes };
