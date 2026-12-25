import type { ESTree } from '@oxlint/plugins';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const IDENTIFIER = /^[\p{ID_Start}$_][\p{ID_Continue}$]*$/v;
const ENUMERATORS = new Set(['entries', 'getOwnPropertyDescriptors', 'getOwnPropertyNames', 'getOwnPropertySymbols', 'keys', 'values']);
const PARTS = new Set(['members', 'mapMembers', 'discriminants']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDistinct = (tags: readonly (string | undefined)[]): boolean => tags.length > 1 && !tags.includes(undefined) && new Set(tags).size === tags.length;

const isFilled = (program: Program, source: Site): boolean => {
    const origin = program.origin(source, 'unescaped');
    const known = program.value(origin);
    return origin?.type === 'ObjectExpression' ? origin.properties.length > 0 : known === undefined || (typeof known.value === 'string' && known.value.length > 0);
};

const tagged = (program: Program, element: ESTree.Node | null) => {
    const call = Nodes.as(element, 'CallExpression');
    const [tag, field, ...others] = program.is(call?.callee, { Schema: ['TaggedStruct'] }) ? (call?.arguments ?? []) : [];
    const name = tag?.type === 'Literal' && typeof tag.value === 'string' && tag.value !== '__proto__' && !/^\d+$/v.test(tag.value) ? tag.value : undefined;
    return tag === undefined || field === undefined || name === undefined || others.length > 0 ? undefined : { name, field, text: `${IDENTIFIER.test(name) ? name : program.text(tag)}: ${program.text(field)}` };
};

const stated = (type: ESTree.TSType): string | undefined => {
    const fields = Nodes.as(type, 'TSTypeLiteral')?.members.map((member) => (member.type === 'TSPropertySignature' && member.readonly ? member : undefined)) ?? [];
    const field = fields.includes(undefined) ? undefined : fields.find((held) => held !== undefined && !held.computed && ((held.key.type === 'Identifier' && held.key.name === '_tag') || Nodes.isLiteral(held.key, '_tag')));
    const tag = Nodes.as(field?.optional === true ? undefined : Nodes.annotation(field), 'TSLiteralType')?.literal;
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
            program.uses(Nodes.call(member) ?? member).map((node) => {
                const pattern = Nodes.as(Nodes.owner(node, 'VariableDeclarator', 'init')?.id ?? Nodes.owner(node, 'AssignmentExpression', 'right')?.left, 'ObjectPattern');
                const isSpread = pattern?.properties.some(Nodes.is('RestElement')) === true || Nodes.owner(Nodes.owner(node, 'SpreadElement', 'argument'), 'ObjectExpression', 'properties') !== undefined;
                const call = Nodes.owner(node, 'CallExpression', 'arguments');
                const method = Nodes.as(call?.callee, 'MemberExpression');
                const name = Nodes.key(method) ?? '';
                const isFirst = call?.arguments[0] === node;
                const isObject = program.isGlobal(method?.object, 'Object');
                const isReflect = program.isGlobal(method?.object, 'Reflect');
                const isAssigned = isObject && name === 'assign' && call !== undefined && call.arguments.length > 1;
                const isEnumerated = isFirst && ((isObject && ENUMERATORS.has(name)) || (isReflect && name === 'ownKeys'));
                const isDefined = isFirst && (isObject || isReflect) && name === 'defineProperty' && call.arguments.length === 3;
                const isWritten = Nodes.owner(Nodes.owner(node, 'MemberExpression', 'object'), 'AssignmentExpression', 'left') !== undefined;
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
            const node = Nodes.call(member);
            const input = node?.arguments.length === 1 ? Nodes.as(node.arguments[0], 'ArrayExpression') : undefined;
            const cases = (input?.elements ?? []).map((element) => tagged(program, element));
            const isRead = (use: ESTree.Node): boolean => {
                const step = program.next(use);
                const isCustom = program.is(step?.callee, { Schema: ['toTaggedUnion'] }) && !Nodes.isLiteral(step?.rest[0], '_tag');
                return isCustom || PARTS.has(Nodes.key(use.parent) ?? '') || program.is(Nodes.as(Nodes.owner(use, 'ArrayExpression', 'elements')?.parent, 'CallExpression')?.callee, { Schema: ['Union'] });
            };
            const isPlain = input !== undefined && program.source.getCommentsInside(input).every((comment) => cases.some((held) => held !== undefined && Nodes.contains(held.field, comment)));
            return (
                node !== undefined &&
                input !== undefined &&
                isDistinct(cases.map((held) => held?.name)) &&
                !program.uses(node).some(isRead) && { node, messageId: 'schema', captures: { $cases: { type: 'ObjectExpression', range: input.range, text: `{ ${cases.map((held) => held?.text).join(', ')} }` } }, to: isPlain ? 'Schema.TaggedUnion($cases)' : undefined }
            );
        },
        check: { TSUnionType: (node, program) => node.parent.type === 'TSTypeAliasDeclaration' && program.runsEffect && isDistinct(node.types.map(stated)) && { node, messageId: 'data' } },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { unions };
