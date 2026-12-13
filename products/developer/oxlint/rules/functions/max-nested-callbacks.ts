import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUITES = new Set(['describe', 'suite']);
const isBranch = Nodes.is('ConditionalExpression', 'LogicalExpression');
const depths = new WeakMap<ESTree.Program, Map<ESTree.Node, number>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const outer = (node: ESTree.Node): ESTree.Node | null => (node.parent !== null && Nodes.unwrap(node.parent) !== node.parent ? outer(node.parent) : node.parent);

const isSuite = (callee: ESTree.Node): boolean =>
    (callee.type === 'MemberExpression' && isSuite(callee.object)) || (callee.type === 'CallExpression' && isSuite(callee.callee)) || (callee.type === 'Identifier' && SUITES.has(callee.name));

const isLevel = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const call = outer(node);
    const isCallback = Nodes.isCallable(node) && call?.type === 'CallExpression' && !isSuite(call.callee);
    return (
        isCallback &&
        (node.generator ? outer(call)?.type === 'CallExpression' : node.body !== null && (node.body.type === 'BlockStatement' || Nodes.has(sourceCode, node.body, { matches: isBranch, enters: (child) => !Nodes.isCallable(child) })))
    );
};

const depth = (sourceCode: SourceCode, node: ESTree.Node | undefined): number =>
    node === undefined ? 0 : depths.getOrInsertComputed(sourceCode.ast, () => new Map()).getOrInsertComputed(node, () => depth(sourceCode, Nodes.closest(node, Nodes.isCallable)) + (isLevel(sourceCode, node) ? 1 : 0));

// --- [COMPOSITION] ---------------------------------------------------------------------

const maxNestedCallbacks = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Bound callback nesting depth',
    messages: { nested: 'Callback {{depth}} levels deep, restate the steps as one pipeline or generator, at most {{max}}' },
    schema: [{ type: 'integer', minimum: 1 }],
    defaultOptions: [3],
    check: {
        'ArrowFunctionExpression, FunctionExpression': (node, { sourceCode, options: [max] }) => {
            const level = depth(sourceCode, node);
            return isLevel(sourceCode, node) && level > Number(max) ? [{ node, messageId: 'nested', data: { depth: level, max: Number(max) } }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { maxNestedCallbacks };
