import type { ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const isExport = Nodes.is('ExportAllDeclaration', 'ExportDefaultDeclaration', 'ExportNamedDeclaration', 'TSExportAssignment');

// --- [OPERATIONS] ----------------------------------------------------------------------

const isEntry = (node: ESTree.Node): boolean => {
    const { parent } = node;
    const inGuard = parent?.type === 'IfStatement' && parent.consequent === node && parent.parent.type === 'Program';
    const atEnd = parent?.type === 'Program' && node.type === 'ExpressionStatement' && parent.body.at(-1) === node && !parent.body.some(isExport);
    return (inGuard && Nodes.isMainGuard(parent)) || atEnd || (!inGuard && parent !== null && parent.type !== 'Program' && !Nodes.isCallable(node) && isEntry(parent));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRunOutsideProgram = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a program run where its module can be imported',
    messages: {
        outside: '`{{name}}` runs where a module can be imported, call it in the last statement of a module exporting nothing, or under `if (import.meta.main)`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { BrowserRuntime: ['runMain'], BunRuntime: ['runMain'], NodeRuntime: ['runMain'] })
                .flatMap((member) => Scopes.uses(sourceCode, member).map(Nodes.call).filter(Nodes.is('CallExpression')))
                .flatMap((invocation) => {
                    const options = Scopes.origin(sourceCode, invocation.arguments[0]);
                    const configure = invocation.arguments.length === 0 || (invocation.arguments.length === 1 && (options?.type === 'ObjectExpression' || (options !== undefined && Scopes.isGlobal(sourceCode, options, 'undefined')) || Nodes.call(invocation) !== undefined));
                    return configure ? Scopes.uses(sourceCode, invocation).map(Nodes.call).filter(Nodes.is('CallExpression')) : [invocation];
                })
                .flatMap((call) => (isEntry(call) ? [] : [{ node: call.callee, messageId: 'outside', data: { name: sourceCode.getText(call.callee) } }])),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRunOutsideProgram };
