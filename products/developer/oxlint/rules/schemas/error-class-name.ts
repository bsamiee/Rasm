import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const errorClassName = defineRule({
    meta: {
        type: 'problem',
        messages: {
            suffix: 'Error class `{{name}}` takes the suffix `Error`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Cause: ['YieldableError'], Data: ['Error', 'TaggedError'], Schema: ['Error', 'TaggedError'] }).forEach((member) => {
                    const owner = Nodes.closest(member, Nodes.isClass);
                    const heritage = owner?.superClass ?? undefined;
                    const id = heritage !== undefined && Nodes.contains(heritage, member) ? (owner?.id ?? null) : null;
                    if (id !== null && !id.name.endsWith('Error')) {
                        context.report({ node: id, messageId: 'suffix', data: { name: id.name } });
                    }
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { errorClassName };
