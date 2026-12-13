import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const union = (sourceCode: SourceCode, site: ESTree.Node, type: ESTree.TSType | undefined) => {
    const query = type?.type === 'TSTypeQuery' ? type.exprName : undefined;
    const schema = query?.type === 'TSQualifiedName' && query.right.name === 'Type' && query.left.type === 'Identifier' ? query.left : undefined;
    const value = schema === undefined ? undefined : Scopes.origin(sourceCode, schema);
    const ref = type?.type === 'TSTypeReference' && type.typeName.type === 'Identifier' ? Scopes.resolve(sourceCode, type.typeName) : undefined;
    const data =
        ref === undefined
            ? undefined
            : Members.uses(sourceCode, { Data: ['taggedEnum'] })
                  .map(Nodes.call)
                  .find((call) => {
                      const argument = call?.typeArguments?.params[0];
                      return argument?.type === 'TSTypeReference' && Scopes.resolve(sourceCode, argument.typeName) === ref && Members.isCore(sourceCode, call?.callee, { Data: ['taggedEnum'] });
                  })?.parent;
    const name = data?.type === 'VariableDeclarator' && data.id.type === 'Identifier' ? data.id : undefined;
    const owner = value?.type === 'CallExpression' && Members.isCore(sourceCode, value.callee, { Schema: ['TaggedUnion'] }) && schema !== undefined ? Scopes.resolve(sourceCode, schema) : Scopes.declared(sourceCode, name);
    return owner !== undefined && Scopes.lookup(sourceCode.getScope(site), owner.name) === owner ? owner.name : undefined;
};

const guard = (node: ESTree.Node, { sourceCode }: { readonly sourceCode: SourceCode }) => {
    const subject = Nodes.tagSubject(node);
    const declaration = subject?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, subject))?.name : undefined;
    const owner = declaration === undefined ? undefined : union(sourceCode, node, declaration.typeAnnotation?.typeAnnotation);
    return owner === undefined ? [] : [{ node, messageId: 'guard' as const, data: { owner } }];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferTaggedUnion = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Use the cases and guards of a locally declared Effect union',
    messages: {
        guard: 'Use {{owner}} to select the case through its guard or match operation',
        construct: 'Build the case through {{owner}} to keep its tag and fields together',
    },
    check: {
        BinaryExpression: guard,
        SwitchStatement: guard,
        ObjectExpression: (node, { sourceCode }) => {
            const tag = Nodes.property(node, '_tag');
            const { parent } = node;
            const returned = parent.type === 'ReturnStatement' ? Nodes.closest(parent, Nodes.isCallable) : undefined;
            const arrow = parent.type === 'ArrowFunctionExpression' && parent.body === node ? parent : undefined;
            const declared = parent.type === 'VariableDeclarator' ? parent.id.typeAnnotation : (returned ?? arrow)?.returnType;
            const type = parent.type === 'TSSatisfiesExpression' ? parent.typeAnnotation : declared?.typeAnnotation;
            const owner = tag?.type === 'Literal' && typeof tag.value === 'string' ? union(sourceCode, node, type) : undefined;
            return owner === undefined ? [] : [{ node, messageId: 'construct', data: { owner } }];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferTaggedUnion };
