import { defineRule, type ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OUTPUT = new Set(['lines', 'streamLines', 'streamString', 'string']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noIgnoredExitCode = defineRule({
    meta: {
        type: 'problem',
        messages: {
            ignored: '`{{name}}` returns output of a failed process as if it succeeded, spawn the command and read `exitCode` beside its output',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const check = (pattern: ESTree.Node | null | undefined) => {
            const fields = pattern?.type === 'ObjectPattern' ? pattern.properties : Scopes.reads(Scopes.declared(sourceCode, pattern)).map(({ parent }) => parent);
            fields.forEach((node) => {
                const name = Nodes.key(node);
                if (node !== null && name !== undefined && OUTPUT.has(name)) {
                    context.report({ node, messageId: 'ignored', data: { name } });
                }
            });
        };
        return {
            Program: () =>
                Members.uses(sourceCode, { ChildProcessSpawner: ['ChildProcessSpawner'] }).forEach((service) => {
                    const { parent } = service;
                    const { id, init } = Nodes.closest(service, (node) => node.type === 'VariableDeclarator') ?? {};
                    if (parent?.type === 'YieldExpression' && parent === init) {
                        check(id);
                    }
                    if (parent?.type === 'ArrayExpression' && id?.type === 'ArrayPattern' && init?.type === 'YieldExpression') {
                        check(id.elements.find((_element, position) => parent.elements[position] === service));
                    }
                    const callback = Nodes.key(parent) === 'use' && parent?.parent?.type === 'CallExpression' ? parent.parent.arguments[0] : undefined;
                    check(Nodes.isCallable(callback) ? callback.params[0] : undefined);
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noIgnoredExitCode };
