import type { ESTree, Fixer, SourceCode } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENUMERATORS = new Set(['entries', 'getOwnPropertyDescriptors', 'getOwnPropertyNames', 'getOwnPropertySymbols', 'keys', 'values']);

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
    return owner !== undefined && Scopes.lookup(sourceCode.getScope(site), owner.name) === owner ? { owner: owner.name, isSchema: name === undefined } : undefined;
};

const guard = (node: ESTree.Node, { sourceCode }: { readonly sourceCode: SourceCode }) => {
    const subject = Nodes.tagSubject(node);
    const declaration = subject?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, subject))?.name : undefined;
    const held = declaration === undefined ? undefined : union(sourceCode, node, declaration.typeAnnotation?.typeAnnotation);
    const tag = node.type === 'BinaryExpression' ? [node.left, node.right].map((side) => Scopes.value(sourceCode, side)?.value).find((value) => typeof value === 'string') : undefined;
    const test = held === undefined || tag === undefined || subject === undefined ? undefined : `${held.owner}${held.isSchema ? `.guards[${JSON.stringify(tag)}]` : `.$is(${JSON.stringify(tag)})`}(${sourceCode.getText(subject)})`;
    const negation = node.type === 'BinaryExpression' && node.operator.startsWith('!') ? '!' : '';
    return held === undefined ? [] : [{ node, messageId: 'guard' as const, data: { owner: held.owner }, to: test === undefined ? undefined : (fixer: Fixer) => fixer.replaceText(node, negation + test) }];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const unions = Rule.family(import.meta.url, {
    'no-tagged-enum-copy': {
        type: 'problem',
        description: 'Preserve the constructors that Data.taggedEnum supplies on property access',
        messages: {
            copy: 'Data.taggedEnum has no own constructors to enumerate. Read the named cases directly',
            overwrite: 'Data.taggedEnum interprets reads of the added properties as case constructors. Keep the helpers separate',
        },
        check: {
            Program: (_, { sourceCode }) =>
                Members.uses(sourceCode, { Data: ['taggedEnum'] })
                    .flatMap((member) => {
                        const call = Nodes.call(member);
                        return call !== undefined && Members.isCore(sourceCode, member, { Data: ['taggedEnum'] }) ? Scopes.uses(sourceCode, call) : [];
                    })
                    .flatMap((node) => {
                        const { parent } = node;
                        const assignment = parent?.type === 'AssignmentExpression' && parent.right === node ? parent.left : undefined;
                        const pattern = parent?.type === 'VariableDeclarator' ? parent.id : assignment;
                        const rest = pattern?.type === 'ObjectPattern' && pattern.properties.some(Nodes.is('RestElement'));
                        const spread = parent?.type === 'SpreadElement' && parent.parent.type === 'ObjectExpression';
                        const call = parent?.type === 'CallExpression' ? parent : undefined;
                        const receiver = call?.callee.type === 'MemberExpression' ? call.callee.object : undefined;
                        const name = Nodes.key(call?.callee);
                        const first = call?.arguments[0] === node;
                        const object = receiver !== undefined && Scopes.isGlobal(sourceCode, receiver, 'Object');
                        const reflect = receiver !== undefined && Scopes.isGlobal(sourceCode, receiver, 'Reflect');
                        const assign = object && name === 'assign' && call !== undefined && call.arguments.length > 1;
                        const enumerate = first && name !== undefined && (object ? ENUMERATORS.has(name) : reflect && name === 'ownKeys');
                        const sources = assign && first ? call.arguments.slice(1) : [];
                        const writes = sources.some((source) => {
                            const origin = Scopes.origin(sourceCode, source, 'unescaped');
                            const value = Scopes.value(sourceCode, origin);
                            return origin?.type === 'ObjectExpression' ? origin.properties.length > 0 : value === undefined || (typeof value.value === 'string' && value.value.length > 0);
                        });
                        const property = parent?.type === 'MemberExpression' && parent.object === node ? parent : undefined;
                        const memberWrite = property?.parent.type === 'AssignmentExpression' && property.parent.left === property;
                        const define = first && (object || reflect) && name === 'defineProperty' && call.arguments.length === 3;
                        const overwrite = writes || define || memberWrite;
                        return overwrite || (assign && !first) || spread || rest || enumerate ? [{ node, messageId: overwrite ? 'overwrite' : 'copy' }] : [];
                    }),
        },
    },
    'prefer-effect-match': {
        type: 'suggestion',
        description: 'Collect repeated decisions on one discriminant in a match or lookup table',
        messages: { dispatch: 'Select by key for constant results, or use Match with one arm per case' },
        check: {
            ConditionalExpression: (node, { sourceCode }) => {
                const subject = node.alternate.type === 'ConditionalExpression' ? Nodes.compared(node.test) : undefined;
                const next = node.alternate.type === 'ConditionalExpression' ? Nodes.compared(node.alternate.test) : undefined;
                const prior = node.parent.type === 'ConditionalExpression' && node.parent.alternate === node ? Nodes.compared(node.parent.test) : undefined;
                return subject !== undefined &&
                    next !== undefined &&
                    (subject.type === 'Identifier' || (subject.type === 'MemberExpression' && subject.object.type === 'Identifier' && Nodes.key(subject) !== undefined)) &&
                    Nodes.equal(sourceCode, subject, next) &&
                    (prior === undefined || !Nodes.equal(sourceCode, subject, prior))
                    ? [{ node, messageId: 'dispatch' }]
                    : [];
            },
        },
    },
    'prefer-tagged-union': {
        type: 'suggestion',
        description: 'Use the cases and guards of a locally declared Effect union',
        messages: {
            data: 'Declare the cases once with Data.TaggedEnum for a type-only union',
            schema: { fix: 'Use `Schema.TaggedUnion` to derive the tagged structs, constructors and guards from the case fields' },
            guard: { suggest: 'Use `{{owner}}` to select the case through its guard or match operation' },
            construct: { suggest: 'Build the case through `{{owner}}` to keep its tag and fields together' },
        },
        uses: { Schema: ['Union'] },
        member: (member, { sourceCode }) => {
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
            const fields = input?.type === 'ArrayExpression' ? input.elements.flatMap((element) => (element?.type === 'CallExpression' ? element.arguments.slice(1) : [])) : [];
            const cases = fields.map((field, position) => `${/^[$\p{ID_Start}_][$\p{ID_Continue}]*$/u.test(tags[position] ?? '') ? (tags[position] ?? '') : JSON.stringify(tags[position])}: ${sourceCode.getText(field)}`).join(', ');
            const isPlain = input !== undefined && sourceCode.getCommentsInside(input).every((comment) => fields.some((field) => Nodes.contains(field, comment)));
            return call !== undefined && input !== undefined && !nested && distinct(tags) ? [{ node: call, messageId: 'schema', captures: { $cases: { type: 'ObjectExpression', range: input.range, text: `{ ${cases} }` } }, to: isPlain ? 'Schema.TaggedUnion($cases)' : undefined }] : [];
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

            BinaryExpression: guard,
            SwitchStatement: guard,
            ObjectExpression: (node, { sourceCode }) => {
                const tag = Nodes.property(node, '_tag');
                const { parent } = node;
                const returned = parent.type === 'ReturnStatement' ? Nodes.closest(parent, Nodes.isCallable) : undefined;
                const arrow = parent.type === 'ArrowFunctionExpression' && parent.body === node ? parent : undefined;
                const declared = parent.type === 'VariableDeclarator' ? parent.id.typeAnnotation : (returned ?? arrow)?.returnType;
                const type = parent.type === 'TSSatisfiesExpression' ? parent.typeAnnotation : declared?.typeAnnotation;
                const held = tag?.type === 'Literal' && typeof tag.value === 'string' ? union(sourceCode, node, type) : undefined;
                const label = tag === undefined ? '' : sourceCode.getText(tag);
                const fields = node.properties.filter((field) => Nodes.key(field) !== '_tag').map((field) => sourceCode.getText(field));
                const empty = held?.isSchema === false ? '' : '{}';
                const input = fields.length === 0 ? empty : `{ ${fields.join(', ')} }`;
                return held === undefined ? [] : [{ node, messageId: 'construct', data: { owner: held.owner }, to: sourceCode.getCommentsInside(node).length > 0 ? undefined : (fixer: Fixer) => fixer.replaceText(node, `${held.owner}${held.isSchema ? `.cases[${label}].make` : `[${label}]`}(${input})`) }];
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { unions };
