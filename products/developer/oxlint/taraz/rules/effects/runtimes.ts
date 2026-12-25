import type { ESTree } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import { Template } from '#/ast/template';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const RUNNER = /^(?:context|run(?:Callback|Fork|(?:Promise|Sync)(?:Exit)?))$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isExport = Node.is('ExportAllDeclaration', 'ExportDefaultDeclaration', 'ExportNamedDeclaration', 'TSExportAssignment');

const isEntry = (program: Program, node: ESTree.Node): boolean => {
    const { parent } = node;
    const branch = Node.owner(node, 'IfStatement', 'consequent');
    const isMain = branch?.parent.type === 'Program' && branch.alternate === null && Template.of('import.meta.main').match(program, branch.test) !== undefined;
    const isLast = parent?.type === 'Program' && node.type === 'ExpressionStatement' && parent.body.at(-1) === node && !parent.body.some(isExport);
    return isMain || isLast || (parent !== null && parent.type !== 'Program' && branch?.parent.type !== 'Program' && !Node.isCallable(node) && isEntry(program, parent));
};

const invocations = (program: Program, node: ESTree.Node): readonly ESTree.CallExpression[] => program.uses(node).flatMap((use) => Node.call(use) ?? []);

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtimes = defineRules(import.meta.url, {
    'no-abandoned-runtime': {
        type: 'problem',
        description: 'Report a ManagedRuntime run or read where it is made, which loses its disposal handle',
        messages: { abandoned: 'This ManagedRuntime loses its disposal handle. Provide the layer to the effect or own the runtime with acquireRelease and disposeEffect' },
        uses: { ManagedRuntime: ['make'] },
        member: (member, program) => {
            const node = Node.call(member);
            const { name, call } = Node.access(node);
            return node !== undefined && program.is(node.callee, { ManagedRuntime: ['make'] }) && (name === 'contextEffect' || (RUNNER.test(name) && call !== undefined)) && { node, messageId: 'abandoned' };
        },
    },
    'no-run-outside-program': {
        type: 'problem',
        description: 'Report a program run where its module can be imported',
        messages: { outside: '`{{name}}` runs where a module can be imported, call it in the last statement of a module exporting nothing, or under `if (import.meta.main)`' },
        uses: { BrowserRuntime: ['runMain'], BunRuntime: ['runMain'], NodeRuntime: ['runMain'] },
        member: (member, program) =>
            invocations(program, member)
                .flatMap((call) => {
                    const [given, ...others] = call.arguments;
                    const options = program.origin(given);
                    const isConfigured = others.length === 0 && (options === undefined || options.type === 'ObjectExpression' || program.isGlobal(options, 'undefined') || Node.call(call) !== undefined);
                    return isConfigured ? invocations(program, call) : [call];
                })
                .map((call) => !isEntry(program, call) && { node: call.callee, messageId: 'outside', data: { name: program.text(call.callee) } }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { runtimes };
