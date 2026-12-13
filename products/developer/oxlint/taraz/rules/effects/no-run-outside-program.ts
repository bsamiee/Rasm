import type { ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const isExport = Nodes.is('ExportAllDeclaration', 'ExportDefaultDeclaration', 'ExportNamedDeclaration', 'TSExportAssignment');

// --- [OPERATIONS] ----------------------------------------------------------------------

const isEntry = (node: ESTree.Node): boolean => {
    const { parent } = node;
    const inGuard = parent?.type === 'IfStatement' && parent.consequent === node && parent.parent.type === 'Program';
    return (inGuard && Nodes.isMainGuard(parent)) || (parent?.type === 'Program' && node.type === 'ExpressionStatement' && !parent.body.some(isExport)) || (!inGuard && parent !== null && parent.type !== 'Program' && isEntry(parent));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRunOutsideProgram = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a program run where its module can be imported',
    messages: {
        outside: '`{{name}}` runs where a module can be imported, call it in the last statement of a module exporting nothing, or under `if (import.meta.main)`',
    },
    check: {
        Program: (_, { sourceCode }) => Members.uses(sourceCode, { BrowserRuntime: ['runMain'], BunRuntime: ['runMain'], NodeRuntime: ['runMain'] }).flatMap((node) => (isEntry(node) ? [] : [{ node, messageId: 'outside', data: { name: sourceCode.getText(node) } }])),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRunOutsideProgram };
