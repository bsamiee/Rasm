import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [VALUES] --------------------------------------------------------------------------

const IDENTIFIER = /^[\p{ID_Start}$_][\p{ID_Continue}$]*$/v;
const ENUMERATORS = new Set(['entries', 'getOwnPropertyDescriptors', 'getOwnPropertyNames', 'getOwnPropertySymbols', 'keys', 'values']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const distinct = (tags: readonly (string | undefined)[]) => tags.length > 1 && !tags.includes(undefined) && new Set(tags).size === tags.length;

// --- [COMPOSITION] ---------------------------------------------------------------------

const unions = Rule.family(import.meta.url, {
    'no-tagged-enum-copy': {
        type: 'problem',
        description: 'Preserve the constructors that Data.taggedEnum supplies on property access',
        messages: { copy: 'Data.taggedEnum has no own constructors to enumerate. Read the named cases directly', overwrite: 'Data.taggedEnum interprets reads of the added properties as case constructors. Keep the helpers separate' },
        uses: { Data: ['taggedEnum'] },
        member: (member, { sourceCode }) => {
            const made = Nodes.call(member);
            return (made === undefined ? [] : Scopes.uses(sourceCode, made)).flatMap((node) => {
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
            });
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
        description: 'Declare a union of tagged cases through its Effect owner',
        messages: { data: 'Declare the cases once with Data.TaggedEnum for a type-only union', schema: { fix: 'Use `Schema.TaggedUnion` to derive the tagged structs, constructors and guards from the case fields' } },
        uses: { Schema: ['Union'] },
        member: (member, { sourceCode }) => {
            const call = Nodes.call(member);
            const input = call?.arguments.length === 1 ? call.arguments[0] : undefined;
            const tags =
                input?.type === 'ArrayExpression'
                    ? input.elements.map((element) => {
                          const tag = element?.type === 'CallExpression' && element.arguments.length === 2 && Members.is(sourceCode, element.callee, { Schema: ['TaggedStruct'] }) ? element.arguments[0] : undefined;
                          return tag?.type === 'Literal' && typeof tag.value === 'string' && tag.value !== '__proto__' && !/^\d+$/v.test(tag.value) ? tag.value : undefined;
                      })
                    : [];
            const nested =
                call !== undefined &&
                Scopes.uses(sourceCode, call).some((use) => {
                    const { parent } = use;
                    const step = Pipes.next(sourceCode, use);
                    const custom = Members.is(sourceCode, step?.callee, { Schema: ['toTaggedUnion'] }) && !Nodes.isLiteral(step?.rest[0], '_tag');
                    const outer = parent?.type === 'ArrayExpression' ? parent.parent : undefined;
                    return custom || (outer?.type === 'CallExpression' && Members.is(sourceCode, outer.callee, { Schema: ['Union'] })) || ['members', 'mapMembers', 'discriminants'].includes(Nodes.key(parent) ?? '');
                });
            const cases = (input?.type === 'ArrayExpression' ? input.elements : []).flatMap((element, position) => {
                const [tag, field] = element?.type === 'CallExpression' ? element.arguments : [];
                const name = tags[position];
                return tag === undefined || field === undefined || name === undefined ? [] : [{ field, text: `${IDENTIFIER.test(name) ? name : sourceCode.getText(tag)}: ${sourceCode.getText(field)}` }];
            });
            const isPlain = input !== undefined && sourceCode.getCommentsInside(input).every((comment) => cases.some(({ field }) => Nodes.contains(field, comment)));
            return call !== undefined && input !== undefined && !nested && distinct(tags) ? [{ node: call, messageId: 'schema', captures: { $cases: { type: 'ObjectExpression', range: input.range, text: `{ ${cases.map(({ text }) => text).join(', ')} }` } }, to: isPlain ? 'Schema.TaggedUnion($cases)' : undefined }] : [];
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
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { unions };
