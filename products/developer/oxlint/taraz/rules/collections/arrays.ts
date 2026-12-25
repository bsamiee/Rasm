import type { ESTree } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const IDENTITY = new Set(['indexOf', 'lastIndexOf']);
const SEARCH = new Set(['findIndex', 'findLastIndex']);
const NATIVE = new Set(['add', 'delete', 'get', 'getOrInsert', 'getOrInsertComputed', 'has', 'set']);
const HASH_ARGS = new Map([...['add', 'get', 'getUnsafe', 'has', 'remove'].map((name) => [name, 2] as const), ...['set', 'modify', 'modifyAt'].map((name) => [name, 3] as const)]);
const KEYED = ['Map', 'Set'];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [KEYS]

const varying = (program: Program, expression: ESTree.Node): number | undefined => {
    const node = Nodes.unwrap(expression);
    const operands = node.type === 'BinaryExpression' && node.operator === '+' ? [node.left, node.right] : [];
    const counts = operands.map((operand) => varying(program, operand));
    const isText = counts.some((count) => count !== undefined);
    const total = operands.reduce((sum, operand, position) => sum + (counts[position] ?? Number(program.value(operand) === undefined)), 0);
    const substitutions = Nodes.as(node, 'TemplateLiteral')?.expressions.filter((part) => program.value(part) === undefined).length;
    return (isText ? total : substitutions) ?? (typeof program.value(node)?.value === 'string' ? 0 : undefined);
};

const isVocabulary = (program: Program, set: Site, receiver: ESTree.Node | undefined): boolean => {
    const words = receiver?.type === 'NewExpression' && program.isGlobal(receiver.callee, 'Set') ? Nodes.as(receiver.arguments[0], 'ArrayExpression') : undefined;
    const isExported = program.definition(set)?.node.parent?.parent?.type === 'ExportNamedDeclaration';
    return (
        words !== undefined &&
        !isExported &&
        words.elements.every((item) => typeof program.value(item)?.value === 'string') &&
        program.reads(set).every((read) => {
            const member = Nodes.owner(read, 'MemberExpression', 'object');
            return Nodes.key(member) === 'has' && Nodes.call(member) !== undefined;
        })
    );
};

const isKey = (program: Program, key: ESTree.Node): boolean => {
    const node = Nodes.outer(key);
    const first = Nodes.argument(node, 0);
    const call = first ?? Nodes.argument(node, 1);
    const { source = '', module = '', name = '' } = program.member(call?.callee) ?? {};
    const arity = /^effect(?:\/|$)/v.test(source) && /^(?:Mutable)?Hash(?:Map|Set)$/v.test(module) ? HASH_ARGS.get(name) : undefined;
    const method = Nodes.as(first?.callee, 'MemberExpression');
    const held = NATIVE.has(Nodes.key(method) ?? '') ? method?.object : undefined;
    const receiver = Nodes.as(program.origin(held), 'NewExpression');
    const type = Nodes.as(Nodes.as(program.annotation(held), 'TSTypeReference')?.typeName, 'Identifier');
    const entries = Nodes.owner(node, 'ArrayExpression', 'elements');
    const rows = entries?.elements[0] === node ? Nodes.owner(entries, 'ArrayExpression', 'elements') : undefined;
    const isBuilt = (list: Site, constructor: string) => {
        const built = Nodes.owner(list, 'NewExpression', 'arguments');
        return built?.arguments[0] === list && program.isGlobal(built?.callee, constructor);
    };
    return (
        (arity !== undefined && call?.arguments.length === arity - Number(first !== undefined)) ||
        (KEYED.some((constructor) => program.isGlobal(receiver?.callee, constructor)) && !(Nodes.key(method) === 'has' && isVocabulary(program, held, receiver))) ||
        (type !== undefined && /^(?:Readonly)?(?:Map|Set)$/v.test(type.name) && !program.binds(type, type.name)) ||
        isBuilt(entries, 'Set') ||
        isBuilt(rows, 'Map') ||
        program.reads(program.bound(node)).some((use) => use.range[0] >= node.range[1] && isKey(program, use))
    );
};

const joined = (node: ESTree.Node, program: Program) => isKey(program, node) && (varying(program, node) ?? 0) > 1 && { node, messageId: 'joined' as const };

// --- [COMPOSITION] ---------------------------------------------------------------------

const arrays = defineRules(import.meta.url, {
    'no-dedupe-by-index-of': {
        type: 'problem',
        description: 'Report deduplication by searching the list for each element',
        messages: { scan: { suggest: '`filter` searches the same array for each element. Index stable keys once, preserving equality and which occurrence survives' } },
        check: {
            CallExpression: (node, program) => {
                const [callback] = node.arguments;
                const items = node.optional ? undefined : Nodes.receiver(node, 'filter');
                const [item, index, array] = Nodes.isCallable(callback) ? callback.params : [];
                const test = Nodes.as(Nodes.returned(items === undefined ? undefined : callback), 'BinaryExpression');
                const sides = test?.operator === '==' || test?.operator === '===' ? [test.left, test.right] : [];
                const search = sides.map((side) => Nodes.as(side, 'CallExpression')).find((side) => side !== undefined);
                const method = search?.optional === false && search.arguments.length === 1 ? Nodes.as(search.callee, 'MemberExpression') : undefined;
                const name = Nodes.key(method) ?? '';
                const isSearched =
                    items !== undefined &&
                    method !== undefined &&
                    !method.optional &&
                    sides.some((side) => side !== search && program.reads(index).includes(side)) &&
                    ((program.variable(method.object) !== undefined && program.variable(method.object) === program.variable(items)) || program.reads(array).includes(method.object)) &&
                    program.isArray(items);
                const [argument] = isSearched ? (search?.arguments ?? []) : [];
                const matched = SEARCH.has(name) ? Nodes.as(Nodes.returned(argument), 'BinaryExpression') : undefined;
                const candidates = Nodes.isCallable(argument) ? program.reads(argument.params[0]) : [];
                const isPair = (candidate: ESTree.Node, held: ESTree.Node): boolean =>
                    (candidates.includes(candidate) && program.reads(item).includes(held)) ||
                    (candidate.type === 'MemberExpression' && held.type === 'MemberExpression' && !candidate.optional && !held.optional && Nodes.key(candidate) !== undefined && Nodes.key(candidate) === Nodes.key(held) && isPair(candidate.object, held.object));
                const isEqual = matched?.operator === '===' && (isPair(matched.left, matched.right) || isPair(matched.right, matched.left));
                return ((IDENTITY.has(name) && argument !== undefined && program.reads(item).includes(argument)) || isEqual) && { node: node.callee, messageId: 'scan', to: name === 'indexOf' && items !== undefined ? Edits.to(program, node, '[...new globalThis.Set($items)]', { $items: items }) : undefined };
            },
        },
    },
    'no-joined-key': {
        type: 'problem',
        description: 'Report compound keys built by joining parts into one string',
        messages: { joined: 'Joined key parts can collide. Use structural equality on the parts or a nested `Map` for identity keys' },
        check: {
            TemplateLiteral: (node, program) => node.expressions.length > 1 && joined(node, program),
            BinaryExpression: (node, program) => node.operator === '+' && joined(node, program),
            CallExpression: (node, program) => {
                const parts = Nodes.as(program.origin(node.optional ? undefined : Nodes.receiver(node, 'join')), 'ArrayExpression');
                return parts !== undefined && parts.elements.filter((part) => part !== null && program.value(part) === undefined).length > 1 && isKey(program, node) && { node, messageId: 'joined' };
            },
        },
    },
    'no-range-by-last-index': {
        type: 'problem',
        description: 'Report deriving a possibly empty interval with the non-empty `Array.range`',
        messages: { range: { suggest: '`Array.range` includes its first element even when the last index precedes it. Iterate the source array keys or construct an array from the interval length' } },
        uses: { Array: ['range'] },
        member: (member, program) => {
            const call = Nodes.call(member);
            const [first, last, ...others] = call?.arguments ?? [];
            const end = Nodes.as(last === undefined ? undefined : Nodes.unwrap(last), 'BinaryExpression');
            const start = program.value(first)?.value;
            const items = Nodes.key(end?.left) === 'length' ? Nodes.as(end?.left, 'MemberExpression')?.object : undefined;
            const isInterval = call?.optional === false && others.length === 0 && typeof start === 'number' && Number.isSafeInteger(start) && end?.operator === '-' && program.value(end.right)?.value === 1;
            const listed = Nodes.as(program.origin(items, 'unescaped'), 'ArrayExpression')?.elements.filter((item) => item?.type !== 'SpreadElement').length;
            const required = Nodes.as(Nodes.mutable(program.annotation(items)), 'TSTupleType')?.elementTypes.filter((part) => part.type !== 'TSRestType' && part.type !== 'TSOptionalType' && (part.type !== 'TSNamedTupleMember' || !part.optional)).length;
            const condition = Nodes.as(Nodes.owner(call, 'ConditionalExpression', 'consequent')?.test, 'BinaryExpression');
            const checked = Nodes.key(condition?.left) === 'length' ? Nodes.as(condition?.left, 'MemberExpression')?.object : undefined;
            const isChecked = items !== undefined && program.variable(items) !== undefined && program.variable(checked) === program.variable(items) && program.isArray(items);
            const threshold = isChecked ? program.value(condition?.right)?.value : undefined;
            const least = [program.value(end?.left)?.value, listed, required, typeof threshold === 'number' && condition?.operator === '>' ? threshold + 1 : undefined, condition?.operator === '>=' ? threshold : undefined];
            const isFilled = typeof start === 'number' && least.some((bound) => typeof bound === 'number' && bound > start);
            return isInterval && !isFilled && { node: call, messageId: 'range', ...(start === 0 && items !== undefined && program.isArray(items) && { captures: { $items: items }, to: '[...$items.keys()]' }) };
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { arrays };
