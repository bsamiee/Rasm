import type { ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ERRORS = { Cause: ['YieldableError'], Data: ['Error', 'TaggedError'], Schema: ['Error', 'TaggedError'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const extended = (node: ESTree.Node, heritage: ESTree.Node): boolean => node === heritage || (node.parent !== null && ((node.parent.type === 'CallExpression' && node.parent.callee === node) || (node.parent.type === 'TSInstantiationExpression' && node.parent.expression === node)) && extended(node.parent, heritage));

// --- [COMPOSITION] ---------------------------------------------------------------------

const errorClassName = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Require the `Error` suffix on error classes',
    messages: { suffix: 'Error class `{{name}}` takes the suffix `Error`' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, ERRORS).flatMap((member) => {
                const owner = Nodes.closest(member, Nodes.isClass);
                return owner?.superClass !== null && owner?.superClass !== undefined && owner.id !== null && !owner.id.name.endsWith('Error') && extended(member, owner.superClass) ? [{ node: owner.id, messageId: 'suffix', data: { name: owner.id.name } }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { errorClassName };
