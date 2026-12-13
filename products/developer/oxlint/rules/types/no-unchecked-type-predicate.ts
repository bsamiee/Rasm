import { defineRule, type ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUncheckedTypePredicate = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a type predicate over a type parameter the caller chooses and no argument checks', recommended: 'recommended' },
        messages: {
            unchecked: '`{{name}}` is chosen by the caller and never tested, derive the narrowed type from an argument, as `<K extends keyof Table>(key: K, value: unknown): value is Table[K]`',
        },
    },
    create: (context) => ({
        '[typeParameters.type="TSTypeParameterDeclaration"] > TSTypeAnnotation > TSTypePredicate': (node: ESTree.TSTypePredicate & { readonly parent: { readonly parent: { readonly params: readonly ESTree.Node[]; readonly typeParameters: ESTree.TSTypeParameterDeclaration } } }) => {
            const { params, typeParameters } = node.parent.parent;
            typeParameters.params
                .filter(({ constraint }) => constraint === null)
                .flatMap((parameter) => context.sourceCode.getDeclaredVariables(parameter))
                .filter((variable) => {
                    const reads = Scopes.reads(variable);
                    return reads.some((read) => Nodes.contains(node, read)) && !reads.some((read) => params.some((param) => Nodes.contains(param, read)));
                })
                .forEach(({ name }) => context.report({ node, messageId: 'unchecked', data: { name } }));
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUncheckedTypePredicate };
