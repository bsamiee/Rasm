import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE = new Set(['add', 'delete', 'get', 'getOrInsert', 'getOrInsertComputed', 'has', 'set']);
const HASH_ARGS = new Map([...['add', 'get', 'getUnsafe', 'has', 'remove'].map((name) => [name, 2] as const), ...['set', 'modify', 'modifyAt'].map((name) => [name, 3] as const)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const stringParts = (sourceCode: SourceCode, expression: ESTree.Node): number | undefined => {
    const node = Nodes.unwrap(expression);
    const joined = node.type === 'BinaryExpression' && node.operator === '+';
    const left = joined ? stringParts(sourceCode, node.left) : undefined;
    const right = joined ? stringParts(sourceCode, node.right) : undefined;
    const total = joined && (left !== undefined || right !== undefined) ? (left ?? Number(Scopes.value(sourceCode, node.left) === undefined)) + (right ?? Number(Scopes.value(sourceCode, node.right) === undefined)) : undefined;
    const substitutions = node.type === 'TemplateLiteral' ? node.expressions.filter((part) => Scopes.value(sourceCode, part) === undefined).length : undefined;
    return total ?? substitutions ?? (typeof Scopes.value(sourceCode, node)?.value === 'string' ? 0 : undefined);
};

const consumesKey = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const { parent } = node;
    const call = parent?.type === 'CallExpression' ? parent : undefined;
    const [first, second] = call?.arguments ?? [];
    const member = first === node || second === node ? Members.of(sourceCode, call?.callee) : undefined;
    const arity = member !== undefined && (member.source === 'effect' || member.source.startsWith('effect/')) && /^(?:Mutable)?Hash(?:Map|Set)$/u.test(member.module) ? HASH_ARGS.get(member.name) : undefined;
    const method = first === node && call?.callee.type === 'MemberExpression' ? Nodes.key(call.callee) : undefined;
    const native = method !== undefined && NATIVE.has(method) && call?.callee.type === 'MemberExpression' ? call.callee.object : undefined;
    const receiver = Scopes.origin(sourceCode, native);
    const source = native === undefined ? undefined : Scopes.resolve(sourceCode, native);
    const vocabulary = method === 'has' && receiver?.type === 'NewExpression' && Scopes.isGlobal(sourceCode, receiver.callee, 'Set') ? receiver.arguments[0] : undefined;
    const declaration = Scopes.definition(source)?.node;
    const exported = declaration?.type === 'VariableDeclarator' && declaration.parent.parent?.type === 'ExportNamedDeclaration';
    const fixed =
        vocabulary?.type === 'ArrayExpression' &&
        !exported &&
        vocabulary.elements.every((item) => typeof Scopes.value(sourceCode, item)?.value === 'string') &&
        source?.references.every(({ identifier, init }) => init || (identifier.parent.type === 'MemberExpression' && identifier.parent.object === identifier && Nodes.key(identifier.parent) === 'has' && Nodes.call(identifier.parent) !== undefined)) === true;
    const annotation = native === undefined ? undefined : Scopes.definition(Scopes.resolve(sourceCode, native))?.name.typeAnnotation?.typeAnnotation;
    const entries = parent?.type === 'ArrayExpression' ? parent : undefined;
    const owner = entries?.parent;
    return (
        (arity !== undefined && call?.arguments.length === arity - Number(first === node)) ||
        (!fixed && receiver?.type === 'NewExpression' && (Scopes.isGlobal(sourceCode, receiver.callee, 'Map') || Scopes.isGlobal(sourceCode, receiver.callee, 'Set'))) ||
        (annotation?.type === 'TSTypeReference' && annotation.typeName.type === 'Identifier' && /^(?:Readonly)?(?:Map|Set)$/u.test(annotation.typeName.name) && !Scopes.binds(sourceCode.getScope(annotation), annotation.typeName.name)) ||
        (owner?.type === 'NewExpression' && owner.arguments[0] === entries && Scopes.isGlobal(sourceCode, owner.callee, 'Set')) ||
        (entries?.elements[0] === node && owner?.type === 'ArrayExpression' && owner.parent.type === 'NewExpression' && owner.parent.arguments[0] === owner && Scopes.isGlobal(sourceCode, owner.parent.callee, 'Map')) ||
        (parent?.type === 'VariableDeclarator' &&
            parent.id.type === 'Identifier' &&
            parent.init === node &&
            parent.parent.type === 'VariableDeclaration' &&
            parent.parent.kind === 'const' &&
            Scopes.reads(sourceCode.getDeclaredVariables(parent)[0]).some((use) => use.range[0] >= parent.range[1] && consumesKey(sourceCode, use))) ||
        (parent !== null && Nodes.unwrap(parent) === Nodes.unwrap(node) && consumesKey(sourceCode, parent))
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noJoinedKey = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report compound keys built by joining parts into one string',
    messages: {
        joined: 'Joined key parts can collide. Use structural equality on the parts or a nested `Map` for identity keys',
    },
    check: {
        TemplateLiteral: (node, { sourceCode }) => (node.expressions.length > 1 && consumesKey(sourceCode, node) && (stringParts(sourceCode, node) ?? 0) > 1 ? [{ node, messageId: 'joined' }] : []),
        BinaryExpression: (node, { sourceCode }) => (node.operator === '+' && consumesKey(sourceCode, node) && (stringParts(sourceCode, node) ?? 0) > 1 ? [{ node, messageId: 'joined' }] : []),
        CallExpression: (node, { sourceCode }) => {
            const { callee } = node;
            const parts = callee.type === 'MemberExpression' && !node.optional && !callee.optional && Nodes.key(callee) === 'join' ? Scopes.origin(sourceCode, callee.object) : undefined;
            return parts?.type === 'ArrayExpression' && parts.elements.filter((part) => part !== null && Scopes.value(sourceCode, part) === undefined).length > 1 && consumesKey(sourceCode, node) ? [{ node, messageId: 'joined' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noJoinedKey };
