import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const distinct = (tags: readonly (string | undefined)[]) => tags.length > 1 && !tags.includes(undefined) && new Set(tags).size === tags.length;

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
        data: 'Declare the cases once with Data.TaggedEnum for a type-only union',
        schema: 'Use Schema.TaggedUnion to derive the tagged structs, constructors and guards from the case fields',
        guard: 'Use {{owner}} to select the case through its guard or match operation',
        construct: 'Build the case through {{owner}} to keep its tag and fields together',
    },
    check: {
        TSUnionType: (node, { sourceCode }) => {
            const alternatives = node.parent.type === 'TSTypeAliasDeclaration' && Members.imported(sourceCode) ? node.types : [];
            const tags = alternatives.map((type) => {
                const field =
                    type.type === 'TSTypeLiteral' && type.members.every((item) => item.type === 'TSPropertySignature' && item.readonly)
                        ? type.members.find((item) => item.type === 'TSPropertySignature' && !item.computed && ((item.key.type === 'Identifier' && item.key.name === '_tag') || Nodes.isLiteral(item.key, '_tag')))
                        : undefined;
                const tag = field?.type === 'TSPropertySignature' && !field.optional ? field.typeAnnotation?.typeAnnotation : undefined;
                return tag?.type === 'TSLiteralType' && tag.literal.type === 'Literal' && typeof tag.literal.value === 'string' ? tag.literal.value : undefined;
            });
            return distinct(tags) ? [{ node, messageId: 'data' }] : [];
        },
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Schema: ['Union'] }).flatMap((member) => {
                const call = Nodes.call(member);
                const input = call?.arguments.length === 1 && Members.isCore(sourceCode, member, { Schema: ['Union'] }) ? call.arguments[0] : undefined;
                const tags =
                    input?.type === 'ArrayExpression'
                        ? input.elements.map((element) => {
                              const tag = element?.type === 'CallExpression' && element.arguments.length === 2 && Members.isCore(sourceCode, element.callee, { Schema: ['TaggedStruct'] }) ? element.arguments[0] : undefined;
                              return tag?.type === 'Literal' && typeof tag.value === 'string' && tag.value !== '__proto__' && !/^\d+$/u.test(tag.value) ? tag.value : undefined;
                          })
                        : [];
                const nested =
                    call !== undefined &&
                    Scopes.uses(sourceCode, call).some((use) => {
                        const { parent } = use;
                        const step = Pipes.next(sourceCode, use);
                        const custom = Members.isCore(sourceCode, step?.callee, { Schema: ['toTaggedUnion'] }) && !Nodes.isLiteral(step?.rest[0], '_tag');
                        const outer = parent?.type === 'ArrayExpression' ? parent.parent : undefined;
                        return custom || (outer?.type === 'CallExpression' && Members.isCore(sourceCode, outer.callee, { Schema: ['Union'] })) || ['members', 'mapMembers', 'discriminants'].includes(Nodes.key(parent) ?? '');
                    });
                return call !== undefined && !nested && distinct(tags) ? [{ node: call, messageId: 'schema' }] : [];
            }),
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
