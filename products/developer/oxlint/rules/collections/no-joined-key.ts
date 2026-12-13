import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COLLECTIONS = new Set(['Map', 'ReadonlyMap', 'ReadonlySet', 'Set']);
const KEYED = new Set(['add', 'delete', 'get', 'has', 'set']);
const INSERTS = new Set(['getOrInsert', 'getOrInsertComputed']);
const HASHED = {
    HashMap: ['get', 'has', 'modify', 'modifyAt', 'remove', 'set'],
    HashSet: ['add', 'has', 'remove'],
    MutableHashMap: ['get', 'has', 'modify', 'modifyAt', 'remove', 'set'],
    MutableHashSet: ['add', 'has', 'remove'],
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const isKey = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const call = node.parent?.type === 'CallExpression' ? node.parent : undefined;
    const method = call?.callee.type === 'MemberExpression' && call.arguments[0] === node ? call.callee : undefined;
    const name = Nodes.key(method) ?? '';
    const definition = method === undefined ? undefined : Scopes.definition(Scopes.resolve(sourceCode, method.object));
    const annotation = definition?.name.typeAnnotation?.typeAnnotation;
    const init = definition?.node.type === 'VariableDeclarator' ? definition.node.init : null;
    const made = init?.type === 'NewExpression' ? init.callee : undefined;
    const collection = annotation?.type === 'TSTypeReference' ? annotation.typeName : made;
    return (
        (call !== undefined && Members.is(sourceCode, call.callee, HASHED) && Pipes.applied(sourceCode, call.callee)?.rest[0] === node) ||
        (method !== undefined && Members.of(sourceCode, method) === undefined && (INSERTS.has(name) || (KEYED.has(name) && collection?.type === 'Identifier' && COLLECTIONS.has(collection.name))))
    );
};

const isCompound = (node: ESTree.Node): boolean =>
    (node.type === 'TemplateLiteral' && node.expressions.length > 1 && node.quasis.slice(1, -1).every(({ value }) => value.cooked !== '')) ||
    (node.type === 'CallExpression' && node.callee.type === 'MemberExpression' && node.callee.object.type === 'ArrayExpression' && node.callee.object.elements.length > 1);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noJoinedKey = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report compound keys built by joining parts into one string',
    messages: {
        joined: 'Parts joined into one string stand for a compound key, key a `HashMap` or `HashSet` by the parts themselves or nest one `Map` in another',
    },
    check: {
        TemplateLiteral: (node, { sourceCode }) => (node.quasis.slice(1, -1).some(({ value }) => value.cooked?.includes('\0') === true) || (isCompound(node) && isKey(sourceCode, node)) ? [{ node, messageId: 'joined' }] : []),
        CallExpression: (node, { sourceCode }) => (Nodes.key(node.callee) === 'join' && (Scopes.value(sourceCode, node.arguments[0])?.value === '\0' || (isCompound(node) && isKey(sourceCode, node))) ? [{ node, messageId: 'joined' }] : []),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noJoinedKey };
