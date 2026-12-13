import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUncheckedTypePredicate = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a type predicate over a type parameter the caller chooses and no argument checks',
    messages: { unchecked: 'Derive `{{name}}` from an input the predicate can verify' },
    check: {
        TSTypePredicate: (node, { sourceCode }) => {
            const owner = node.parent.parent;
            return Nodes.isCallable(owner) && owner.body !== null
                ? (owner.typeParameters?.params ?? []).flatMap((parameter) =>
                      parameter.constraint?.type === 'TSNeverKeyword'
                          ? []
                          : sourceCode.getDeclaredVariables(parameter).flatMap((variable) => {
                                const reads = Scopes.reads(variable);
                                return reads.some((read) => Nodes.contains(node, read)) && !reads.some((read) => owner.params.some((param) => Nodes.contains(param, read))) ? [{ node: parameter, messageId: 'unchecked', data: { name: variable.name } }] : [];
                            }),
                  )
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUncheckedTypePredicate };
