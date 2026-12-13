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
            const bindings = Nodes.isCallable(owner)
                ? sourceCode.getDeclaredVariables(owner).filter(({ defs, references }) => defs.some(({ type }) => type === 'Parameter') && references.some((reference) => reference.identifier.parent.type !== 'TSTypeQuery' && reference.identifier.parent.type !== 'TSQualifiedName' && reference.isRead()))
                : [];
            return Nodes.isCallable(owner) && owner.body !== null
                ? (owner.typeParameters?.params ?? []).flatMap((parameter) =>
                      parameter.constraint?.type === 'TSNeverKeyword'
                          ? []
                          : sourceCode.getDeclaredVariables(parameter).flatMap((variable) => {
                                const reads = Scopes.reads(variable);
                                const checked = owner.params.some((param) => reads.some((read) => Nodes.contains(param, read)) && ((param.type === 'Identifier' && param.name === 'this') || bindings.some(({ identifiers }) => identifiers.some((identifier) => Nodes.contains(param, identifier)))));
                                return reads.some((read) => Nodes.contains(node, read)) && !checked ? [{ node: parameter, messageId: 'unchecked', data: { name: variable.name } }] : [];
                            }),
                  )
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUncheckedTypePredicate };
