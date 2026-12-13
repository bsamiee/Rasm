import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OUTPUT = new Set(['lines', 'streamLines', 'streamString', 'string']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noIgnoredExitCode = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report process output read without its exit code', recommended: 'recommended' },
        messages: {
            ignored: '`{{name}}` returns output of a failed process as if it succeeded, spawn the command and read `exitCode` beside its output',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { ChildProcessSpawner: ['ChildProcessSpawner'] })
                    .flatMap((service) => {
                        const { parent } = service;
                        const { id, init } = Nodes.closest(service, (node) => node.type === 'VariableDeclarator') ?? {};
                        const callback = Nodes.key(parent) === 'use' && parent?.parent?.type === 'CallExpression' ? parent.parent.arguments[0] : undefined;
                        return [
                            parent?.type === 'YieldExpression' && parent === init ? id : undefined,
                            parent?.type === 'ArrayExpression' && id?.type === 'ArrayPattern' && init?.type === 'YieldExpression' ? id.elements.find((_element, position) => parent.elements[position] === service) : undefined,
                            Nodes.isCallable(callback) ? callback.params[0] : undefined,
                        ];
                    })
                    .flatMap((pattern) => (pattern?.type === 'ObjectPattern' ? pattern.properties : Scopes.reads(Scopes.declared(sourceCode, pattern)).map(({ parent }) => parent)))
                    .flatMap((node) => (node === null ? [] : [{ node, name: Nodes.key(node) ?? '' }]))
                    .filter(({ name }) => OUTPUT.has(name))
                    .forEach(({ node, name }) => context.report({ node, messageId: 'ignored', data: { name } })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noIgnoredExitCode };
