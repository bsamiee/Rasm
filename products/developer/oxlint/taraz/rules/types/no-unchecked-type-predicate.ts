import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUncheckedTypePredicate = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a type predicate over a type parameter the caller chooses and no argument checks',
    messages: { unchecked: 'Derive `{{name}}` from an input the predicate can verify' },
    check: {
        'TSTypeAnnotation > TSTypePredicate': (node, { sourceCode }) => {
            const owner = node.type === 'TSTypePredicate' ? node.parent.parent : null;
            const body = Nodes.isCallable(owner) ? owner.body : null;
            const parameters = Nodes.isCallable(owner) && body !== null ? (owner.typeParameters?.params ?? []) : [];
            const generics = parameters.flatMap((parameter) => sourceCode.getDeclaredVariables(parameter).map((variable) => ({ parameter, variable, reads: Scopes.reads(variable) })));
            const bindings = generics.length > 0 && Nodes.isCallable(owner) ? sourceCode.getDeclaredVariables(owner).filter(({ defs }) => defs.some(({ type }) => type === 'Parameter')) : [];
            const witnessed =
                body === null || !Nodes.isCallable(owner)
                    ? []
                    : owner.params.filter((param) => {
                          const annotation = 'typeAnnotation' in param ? param.typeAnnotation?.typeAnnotation : undefined;
                          const type = annotation?.type === 'TSTypeOperator' && annotation.operator === 'readonly' ? annotation.typeAnnotation : annotation;
                          const named = type?.type === 'TSTypeReference' && type.typeName.type === 'Identifier' ? type.typeName : undefined;
                          const array = type?.type === 'TSArrayType' || type?.type === 'TSTupleType' || (named !== undefined && (named.name === 'Array' || named.name === 'ReadonlyArray') && !Scopes.binds(sourceCode.getScope(named), named.name));
                          const predicate = type?.type === 'TSFunctionType' && type.returnType.typeAnnotation.type === 'TSTypePredicate' && !type.returnType.typeAnnotation.asserts;
                          const erased = (type?.type === 'TSUnionType' && type.types.some(Nodes.is('TSUnknownKeyword', 'TSAnyKeyword'))) || (type?.type === 'TSIntersectionType' && type.types.some(Nodes.is('TSAnyKeyword')));
                          const explicitThis = param.type === 'Identifier' && param.name === 'this';
                          return (
                              !erased &&
                              ((explicitThis &&
                                  Nodes.has(sourceCode, body, {
                                      matches: Nodes.is('ThisExpression'),
                                      enters: (child) => !Nodes.is('FunctionDeclaration', 'FunctionExpression', 'ClassDeclaration', 'ClassExpression')(child),
                                  })) ||
                                  bindings.some(
                                      ({ identifiers, references }) =>
                                          identifiers.some((identifier) => Nodes.contains(param, identifier)) &&
                                          references.some((reference) => {
                                              const {
                                                  identifier,
                                                  identifier: { parent },
                                              } = reference;
                                              const discarded =
                                                  parent.type === 'ExpressionStatement' ||
                                                  (parent.type === 'UnaryExpression' && (parent.operator === 'void' || parent.operator === 'typeof')) ||
                                                  (array && parent.type === 'MemberExpression' && parent.object === identifier && Nodes.key(parent) === 'length') ||
                                                  (predicate && parent.type === 'CallExpression' && parent.callee === identifier && (parent.parent.type === 'ExpressionStatement' || (parent.parent.type === 'UnaryExpression' && parent.parent.operator === 'void')));
                                              return reference.isRead() && !discarded && parent.type !== 'TSTypeQuery' && parent.type !== 'TSQualifiedName' && Nodes.contains(body, identifier);
                                          }),
                                  ))
                          );
                      });
            const checked = (parameter: (typeof parameters)[number], seen: ReadonlySet<typeof parameter> = new Set()): boolean => {
                const reads = generics.find((entry) => entry.parameter === parameter)?.reads ?? [];
                return (
                    !seen.has(parameter) &&
                    (witnessed.some((param) => reads.some((read) => Nodes.contains(param, read))) || parameters.some((other) => other.constraint !== null && reads.some((read) => other.constraint !== null && Nodes.contains(other.constraint, read)) && checked(other, new Set([...seen, parameter]))))
                );
            };
            return generics.flatMap(({ parameter, variable, reads }) => (parameter.constraint?.type !== 'TSNeverKeyword' && reads.some((read) => Nodes.contains(node, read)) && !checked(parameter) ? [{ node: parameter, messageId: 'unchecked', data: { name: variable.name } }] : []));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUncheckedTypePredicate };
