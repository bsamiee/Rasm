import { defineRule } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUncheckedTypePredicate = defineRule({
    meta: {
        type: 'problem',
        messages: {
            unchecked: '`{{name}}` is chosen by the caller and never tested, derive the narrowed type from an argument, as `<K extends keyof Table>(key: K, value: unknown): value is Table[K]`',
        },
    },
    create: (context) => ({
        TSTypePredicate: (node) => {
            const signature = node.parent.parent;
            if (signature !== null && 'params' in signature && 'typeParameters' in signature && signature.typeParameters?.type === 'TSTypeParameterDeclaration') {
                signature.typeParameters.params
                    .filter(({ constraint }) => constraint === null)
                    .flatMap((parameter) => context.sourceCode.getDeclaredVariables(parameter))
                    .filter((variable) => {
                        const reads = Scopes.reads(variable);
                        return reads.some((read) => Nodes.contains(node, read)) && !reads.some((read) => signature.params.some((param) => Nodes.contains(param, read)));
                    })
                    .forEach(({ name }) => context.report({ node, messageId: 'unchecked', data: { name } }));
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUncheckedTypePredicate };
