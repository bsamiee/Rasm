import { isIdentifierName } from '@babel/helper-validator-identifier';
import type { ESTree } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const ENUMERATORS = new Set(['entries', 'getOwnPropertyDescriptors', 'getOwnPropertyNames', 'getOwnPropertySymbols', 'keys', 'values']);
const PARTS = new Set(['members', 'mapMembers', 'discriminants']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDistinct = (tags: readonly (string | undefined)[]): boolean => tags.length > 1 && !tags.includes(undefined) && new Set(tags).size === tags.length;

const isFilled = (program: Program, source: Node): boolean => {
    const origin = program.origin(source, 'unescaped');
    const constant = program.value(origin);
    return origin?.type === 'ObjectExpression' ? origin.properties.length > 0 : constant === undefined || (typeof constant.value === 'string' && constant.value.length > 0);
};

const readCase = (program: Program, element: ESTree.Node | null) => {
    const call = Node.as(element, 'CallExpression');
    const [tag, field, ...others] = program.is(call?.callee, { Schema: ['TaggedStruct'] }) ? (call?.arguments ?? []) : [];
    const name = tag?.type === 'Literal' && typeof tag.value === 'string' && tag.value !== '__proto__' && !/^\d+$/v.test(tag.value) ? tag.value : undefined;
    return tag === undefined || field === undefined || name === undefined || others.length > 0 ? undefined : { name, text: `${isIdentifierName(name) ? name : program.source.getText(tag)}: ${program.source.getText(field)}` };
};

const tagOf = (type: ESTree.TSType): string | undefined => {
    const fields = Node.as(type, 'TSTypeLiteral')?.members.map((member) => (member.type === 'TSPropertySignature' && member.readonly ? member : undefined)) ?? [];
    const field = fields.includes(undefined) ? undefined : fields.find((member) => member !== undefined && !member.computed && ((member.key.type === 'Identifier' && member.key.name === '_tag') || Node.isLiteral(member.key, '_tag')));
    const tag = Node.as(field?.optional === true ? undefined : Node.annotation(field), 'TSLiteralType')?.literal;
    return tag?.type === 'Literal' && typeof tag.value === 'string' ? tag.value : undefined;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const unions = defineRules(import.meta.url, {
    'no-tagged-enum-copy': {
        type: 'problem',
        description: 'Preserve the constructors that Data.taggedEnum supplies on property access',
        messages: { copy: 'Data.taggedEnum has no own constructors to enumerate. Read the named cases directly', overwrite: 'Data.taggedEnum interprets reads of the added properties as case constructors. Keep the helpers separate' },
        uses: { Data: ['taggedEnum'] },
        member: (member, program) =>
            program.uses(Node.call(member) ?? member).map((node) => {
                const pattern = Node.as(Node.owner(node, 'VariableDeclarator', 'init')?.id ?? Node.owner(node, 'AssignmentExpression', 'right')?.left, 'ObjectPattern');
                const isSpread = pattern?.properties.some(Node.is('RestElement')) === true || Node.owner(Node.owner(node, 'SpreadElement', 'argument'), 'ObjectExpression', 'properties') !== undefined;
                const call = Node.owner(node, 'CallExpression', 'arguments');
                const method = Node.as(call?.callee, 'MemberExpression');
                const name = Node.key(method) ?? '';
                const isFirst = call?.arguments[0] === node;
                const isObject = program.isGlobal(method?.object, 'Object');
                const isReflect = program.isGlobal(method?.object, 'Reflect');
                const isAssigned = isObject && name === 'assign' && call !== undefined && call.arguments.length > 1;
                const isEnumerated = isFirst && ((isObject && ENUMERATORS.has(name)) || (isReflect && name === 'ownKeys'));
                const isDefined = isFirst && (isObject || isReflect) && name === 'defineProperty' && call.arguments.length === 3;
                const isWritten = Node.owner(Node.access(node).member, 'AssignmentExpression', 'left') !== undefined;
                const isOverwritten = isDefined || isWritten || (isAssigned && isFirst && call.arguments.slice(1).some((source) => isFilled(program, source)));
                return (isOverwritten || (isAssigned && !isFirst) || isSpread || isEnumerated) && { node, messageId: isOverwritten ? 'overwrite' : 'copy' };
            }),
    },
    'prefer-tagged-union': {
        type: 'suggestion',
        description: 'Declare a union of tagged cases through its Effect owner',
        messages: { data: 'Declare the cases once with Data.TaggedEnum for a type-only union', schema: { fix: 'Use `Schema.TaggedUnion` to derive the tagged structs, constructors and guards from the case fields' } },
        uses: { Schema: ['Union'] },
        member: (member, program) => {
            const node = Node.call(member);
            const input = node?.arguments.length === 1 ? Node.as(node.arguments[0], 'ArrayExpression') : undefined;
            const cases = (input?.elements ?? []).map((element) => readCase(program, element));
            const isRead = (use: ESTree.Node): boolean => {
                const step = program.next(use);
                const isCustom = program.is(step?.callee, { Schema: ['toTaggedUnion'] }) && !Node.isLiteral(step?.rest[0], '_tag');
                return isCustom || PARTS.has(Node.key(use.parent) ?? '') || program.is(Node.as(Node.owner(use, 'ArrayExpression', 'elements')?.parent, 'CallExpression')?.callee, { Schema: ['Union'] });
            };
            return (
                node !== undefined &&
                input !== undefined &&
                isDistinct(cases.map((row) => row?.name)) &&
                !program.uses(node).some(isRead) && { node, messageId: 'schema', captures: { $cases: { type: 'ObjectExpression', range: input.range, text: `{ ${cases.map((row) => row?.text).join(', ')} }` } }, to: 'Schema.TaggedUnion($cases)' }
            );
        },
        check: { TSUnionType: (node, program) => node.parent.type === 'TSTypeAliasDeclaration' && program.effects.used && isDistinct(node.types.map(tagOf)) && { node, messageId: 'data' } },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { unions };
