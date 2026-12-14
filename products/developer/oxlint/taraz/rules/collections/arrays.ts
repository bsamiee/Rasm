import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EQUALITY = new Set(['==', '===']);
const IDENTITY = new Set(['indexOf', 'lastIndexOf']);
const SEARCH = new Set(['findIndex', 'findLastIndex']);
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

const arrays = Rule.family(import.meta.url, {
    'no-dedupe-by-index-of': {
        type: 'problem',
        description: 'Report deduplication by searching the list for each element',
        messages: {
            scan: '`filter` searches the same array for each element. Index stable keys once, preserving equality and which occurrence survives',
        },
        check: {
            CallExpression: ({ callee, arguments: [callback], optional }, { sourceCode }) => {
                const filter = callee.type === 'MemberExpression' && !callee.optional && !optional && Nodes.key(callee) === 'filter' && Nodes.isCallable(callback) ? callee : undefined;
                const test = filter === undefined ? undefined : Nodes.returned(callback);
                const [left, right] = test?.type === 'BinaryExpression' && EQUALITY.has(test.operator) ? [test.left, test.right] : [];
                const search = (left?.type === 'CallExpression' ? left : undefined) ?? (right?.type === 'CallExpression' ? right : undefined);
                const position = search === left ? right : left;
                const method = search?.callee.type === 'MemberExpression' && !search.optional && !search.callee.optional && search.arguments.length === 1 ? search.callee : undefined;
                const member = Nodes.key(method) ?? '';
                const [item, index, array] = method !== undefined && Nodes.isCallable(callback) ? callback.params : [];
                const receiver = method !== undefined && (IDENTITY.has(member) || SEARCH.has(member)) && position !== undefined && Scopes.reads(Scopes.declared(sourceCode, index)).includes(position) ? Scopes.resolve(sourceCode, method.object) : undefined;
                const sameArray = method !== undefined && filter !== undefined && receiver !== undefined && (receiver === Scopes.resolve(sourceCode, filter.object) || Scopes.reads(Scopes.declared(sourceCode, array)).includes(method.object)) && Scopes.array(sourceCode, filter.object);
                const [argument] = sameArray ? (search?.arguments ?? []) : [];
                const matched = SEARCH.has(member) && Nodes.isCallable(argument) ? Nodes.returned(argument) : undefined;
                const readsItem = Scopes.reads(Scopes.declared(sourceCode, item));
                const readsCandidate = Nodes.isCallable(argument) ? Scopes.reads(Scopes.declared(sourceCode, argument.params[0])) : [];
                const equivalent =
                    matched?.type === 'BinaryExpression' &&
                    matched.operator === '===' &&
                    [
                        [matched.left, matched.right],
                        [matched.right, matched.left],
                    ].some(
                        ([candidate, held]) =>
                            candidate !== undefined &&
                            held !== undefined &&
                            ((readsCandidate.includes(candidate) && readsItem.includes(held)) ||
                                (candidate.type === 'MemberExpression' && held.type === 'MemberExpression' && !candidate.optional && !held.optional && Nodes.key(candidate) !== undefined && Nodes.key(candidate) === Nodes.key(held) && readsCandidate.includes(candidate.object) && readsItem.includes(held.object))),
                    );
                return (IDENTITY.has(member) && argument !== undefined && readsItem.includes(argument)) || equivalent ? [{ node: callee, messageId: 'scan' }] : [];
            },
        },
    },
    'no-joined-key': {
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
    },
    'no-range-by-last-index': {
        type: 'problem',
        description: 'Report deriving a possibly empty interval with the non-empty `Array.range`',
        messages: {
            range: '`Array.range` includes its first element even when the last index precedes it. Iterate the source array keys or construct an array from the interval length',
        },
        members: [
            [
                { Array: ['range'] },
                (member, { sourceCode }) => {
                    const call = Nodes.call(member);
                    const [first, last, extra] = call?.arguments ?? [];
                    const end = last === undefined ? undefined : Nodes.unwrap(last);
                    const start = Scopes.value(sourceCode, first)?.value;
                    const interval = call !== undefined && !call.optional && extra === undefined && typeof start === 'number' && Number.isSafeInteger(start) && end?.type === 'BinaryExpression' && end.operator === '-' && Scopes.value(sourceCode, end.right)?.value === 1;
                    const exclusive = interval ? Scopes.value(sourceCode, end.left)?.value : undefined;
                    const object = interval && end.left.type === 'MemberExpression' && Nodes.key(end.left) === 'length' ? end.left.object : undefined;
                    const array = Scopes.origin(sourceCode, object, 'unescaped');
                    const target = object?.type === 'Identifier' ? Scopes.resolve(sourceCode, object) : undefined;
                    const written = Scopes.definition(target)?.name.typeAnnotation?.typeAnnotation;
                    const tuple = written?.type === 'TSTypeOperator' && written.operator === 'readonly' ? written.typeAnnotation : written;
                    const fixed = array?.type === 'ArrayExpression' ? array.elements.filter((item) => item?.type !== 'SpreadElement').length : undefined;
                    const required = tuple?.type === 'TSTupleType' ? tuple.elementTypes.filter((part) => part.type !== 'TSRestType' && part.type !== 'TSOptionalType' && (part.type !== 'TSNamedTupleMember' || !part.optional)).length : undefined;
                    const branch = call?.parent.type === 'ConditionalExpression' ? call.parent : undefined;
                    const condition = branch?.consequent === call && branch?.test.type === 'BinaryExpression' ? branch.test : undefined;
                    const comparison = condition?.left;
                    const checked = object !== undefined && comparison?.type === 'MemberExpression' && Nodes.key(comparison) === 'length' && target !== undefined && Scopes.resolve(sourceCode, comparison.object) === target && Scopes.array(sourceCode, object);
                    const threshold = checked ? Scopes.value(sourceCode, condition?.right)?.value : undefined;
                    const guarded = typeof start === 'number' && typeof threshold === 'number' && ((condition?.operator === '>' && threshold >= start) || (condition?.operator === '>=' && threshold > start));
                    const nonEmpty = interval && (guarded || [exclusive, fixed, required].some((bound) => typeof bound === 'number' && bound > start));
                    return interval && !nonEmpty ? [{ node: call, messageId: 'range' }] : [];
                },
            ],
        ],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { arrays };
