import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Templates } from '#/ast/templates';
import { Rule } from '#/rule';

// --- [VALUES] --------------------------------------------------------------------------

const RUNNER = /^run(?:Callback|Fork|(?:Promise|Sync)(?:Exit)?)$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isExport = Nodes.is('ExportAllDeclaration', 'ExportDefaultDeclaration', 'ExportNamedDeclaration', 'TSExportAssignment');

const isEntry = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const { parent } = node;
    const inBranch = parent?.type === 'IfStatement' && parent.consequent === node && parent.parent.type === 'Program';
    const atEnd = parent?.type === 'Program' && node.type === 'ExpressionStatement' && parent.body.at(-1) === node && !parent.body.some(isExport);
    return (inBranch && parent.alternate === null && Templates.match(sourceCode, 'import.meta.main', parent.test) !== undefined) || atEnd || (!inBranch && parent !== null && parent.type !== 'Program' && !Nodes.isCallable(node) && isEntry(sourceCode, parent));
};

const invocations = (sourceCode: SourceCode, node: ESTree.Node): readonly ESTree.CallExpression[] => Scopes.uses(sourceCode, node).map(Nodes.call).filter(Nodes.is('CallExpression'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtimes = Rule.family(import.meta.url, {
    'no-abandoned-runtime': {
        type: 'problem',
        description: 'Report a ManagedRuntime run or read where it is made, which loses its disposal handle',
        messages: { abandoned: 'This ManagedRuntime loses its disposal handle. Provide the layer to the effect or own the runtime with acquireRelease and disposeEffect' },
        check: {
            MemberExpression: (node, { sourceCode }) => {
                const { object } = node;
                const name = Nodes.key(node) ?? '';
                const starts = name === 'contextEffect' || ((RUNNER.test(name) || name === 'context') && Nodes.call(node) !== undefined);
                return starts && object.type === 'CallExpression' && Members.is(sourceCode, object.callee, { ManagedRuntime: ['make'] }) ? [{ node: object, messageId: 'abandoned' }] : [];
            },
        },
    },
    'no-run-outside-program': {
        type: 'problem',
        description: 'Report a program run where its module can be imported',
        messages: { outside: '`{{name}}` runs where a module can be imported, call it in the last statement of a module exporting nothing, or under `if (import.meta.main)`' },
        uses: { BrowserRuntime: ['runMain'], BunRuntime: ['runMain'], NodeRuntime: ['runMain'] },
        member: (member, { sourceCode }) =>
            invocations(sourceCode, member)
                .flatMap((invocation) => {
                    const options = Scopes.origin(sourceCode, invocation.arguments[0]);
                    const configure = invocation.arguments.length === 0 || (invocation.arguments.length === 1 && (options?.type === 'ObjectExpression' || (options !== undefined && Scopes.isGlobal(sourceCode, options, 'undefined')) || Nodes.call(invocation) !== undefined));
                    return configure ? invocations(sourceCode, invocation) : [invocation];
                })
                .flatMap((call) => (isEntry(sourceCode, call) ? [] : [{ node: call.callee, messageId: 'outside', data: { name: sourceCode.getText(call.callee) } }])),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { runtimes };
