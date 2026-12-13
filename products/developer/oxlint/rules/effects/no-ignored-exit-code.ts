import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OUTPUT = new Set(['lines', 'streamLines', 'streamString', 'string']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noIgnoredExitCode = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report process output read without its exit code',
    messages: {
        ignored: '`{{name}}` returns output of a failed process as if it succeeded, spawn the command and read `exitCode` beside its output',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { ChildProcessSpawner: ['ChildProcessSpawner'] })
                .flatMap((service) => {
                    const { parent } = service;
                    const { id, init } = Nodes.closest(service, Nodes.is('VariableDeclarator')) ?? {};
                    const callback = Nodes.key(parent) === 'use' ? Nodes.call(parent)?.arguments[0] : undefined;
                    return [
                        parent?.type === 'YieldExpression' && parent === init ? id : undefined,
                        parent?.type === 'ArrayExpression' && id?.type === 'ArrayPattern' && init?.type === 'YieldExpression' ? id.elements.find((_element, position) => parent.elements[position] === service) : undefined,
                        Nodes.isCallable(callback) ? callback.params[0] : undefined,
                    ];
                })
                .flatMap((pattern) => (pattern?.type === 'ObjectPattern' ? pattern.properties : Scopes.reads(Scopes.declared(sourceCode, pattern)).map(({ parent }) => parent)))
                .flatMap((node) => {
                    const name = Nodes.key(node);
                    return node !== null && name !== undefined && OUTPUT.has(name) ? [{ node, messageId: 'ignored', data: { name } }] : [];
                }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noIgnoredExitCode };
