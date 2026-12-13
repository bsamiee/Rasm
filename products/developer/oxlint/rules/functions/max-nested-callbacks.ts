import { defineRule, type ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUITES = new Set(['describe', 'suite']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const outer = (node: ESTree.Node): ESTree.Node | null => (node.parent !== null && Nodes.unwrap(node.parent) !== node.parent ? outer(node.parent) : node.parent);

const isSuite = (callee: ESTree.Node): boolean =>
    (callee.type === 'MemberExpression' && isSuite(callee.object)) || (callee.type === 'CallExpression' && isSuite(callee.callee)) || (callee.type === 'Identifier' && SUITES.has(callee.name));

// --- [COMPOSITION] ---------------------------------------------------------------------

const maxNestedCallbacks = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Bound callback nesting depth', recommended: 'recommended' },
        messages: { nested: 'Callback {{depth}} levels deep, restate the steps as one pipeline or generator, at most {{max}}' },
        schema: [{ type: 'integer', minimum: 1 }],
        defaultOptions: [3],
    },
    create: (context) => {
        const depths = new Map<ESTree.Node, number>();
        const branching = new Set<ESTree.Node>();
        const isLevel = (node: ESTree.Node): boolean => {
            const call = outer(node);
            const isCallback = Nodes.isCallable(node) && call?.type === 'CallExpression' && !isSuite(call.callee);
            return isCallback && (node.generator ? outer(call)?.type === 'CallExpression' : node.body?.type === 'BlockStatement' || branching.has(node));
        };
        const depth = (node: ESTree.Node | undefined): number => (node === undefined ? 0 : depths.getOrInsertComputed(node, () => depth(Nodes.closest(node, Nodes.isCallable)) + (isLevel(node) ? 1 : 0)));
        const branch = (node: ESTree.Node) => {
            const callable = Nodes.closest(node, Nodes.isCallable);
            if (callable !== undefined) {
                branching.add(callable);
            }
        };
        const report = (node: ESTree.Node) => {
            const max = Number(context.options[0]);
            if (isLevel(node) && depth(node) > max) {
                context.report({ node, messageId: 'nested', data: { depth: depth(node), max } });
            }
        };
        return {
            ConditionalExpression: branch,
            LogicalExpression: branch,
            'ArrowFunctionExpression:exit': report,
            'FunctionExpression:exit': report,
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { maxNestedCallbacks };
