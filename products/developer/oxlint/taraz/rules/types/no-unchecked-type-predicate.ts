import type { ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUncheckedTypePredicate = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a type predicate over a type parameter the caller chooses and no argument checks',
    messages: { unchecked: '`{{name}}` is chosen by the caller and never tested, derive the narrowed type from an argument, as `<K extends keyof Table>(key: K, value: unknown): value is Table[K]`' },
    check: {
        '[typeParameters.type="TSTypeParameterDeclaration"] > TSTypeAnnotation > TSTypePredicate': (node: ESTree.TSTypePredicate & { readonly parent: { readonly parent: { readonly params: readonly ESTree.Node[]; readonly typeParameters: ESTree.TSTypeParameterDeclaration } } }, { sourceCode }) => {
            const { params, typeParameters } = node.parent.parent;
            return typeParameters.params
                .filter(({ constraint }) => constraint === null)
                .flatMap((parameter) =>
                    sourceCode.getDeclaredVariables(parameter).flatMap((variable) => {
                        const reads = Scopes.reads(variable);
                        return reads.some((read) => Nodes.contains(node, read)) && !reads.some((read) => params.some((param) => Nodes.contains(param, read))) ? [{ node: parameter, messageId: 'unchecked', data: { name: variable.name } }] : [];
                    }),
                );
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUncheckedTypePredicate };
