import type { ESTree } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { Template } from '#/ast/template';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const IDENTITY = new Set(['indexOf', 'lastIndexOf']);
const SEARCH = new Set(['findIndex', 'findLastIndex']);
const NATIVE = new Set(['add', 'delete', 'get', 'getOrInsert', 'getOrInsertComputed', 'has', 'set']);
const KEYED = { HashMap: ['get', 'getUnsafe', 'has', 'remove'], HashSet: ['add', 'has', 'remove'], MutableHashMap: ['get', 'has', 'remove'], MutableHashSet: ['add', 'has', 'remove'] } satisfies Selector;
const KEYED_VALUES = { HashMap: ['modify', 'modifyAt', 'set'], MutableHashMap: ['modify', 'modifyAt', 'set'] } satisfies Selector;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [KEYS]

const countVariables = (program: Program, expression: ESTree.Node): number | undefined => {
    const node = Node.unwrap(expression);
    const operands = node.type === 'BinaryExpression' && node.operator === '+' ? [node.left, node.right] : [];
    const counts = operands.map((operand) => countVariables(program, operand));
    const isText = counts.some((count) => count !== undefined);
    const total = operands.reduce((sum, operand, position) => sum + (counts[position] ?? Number(program.value(operand) === undefined)), 0);
    const substitutions = Node.as(node, 'TemplateLiteral')?.expressions.filter((part) => program.value(part) === undefined).length;
    return (isText ? total : substitutions) ?? (typeof program.value(node)?.value === 'string' ? 0 : undefined);
};

const isVocabulary = (program: Program, set: Node, receiver: ESTree.Node | undefined): boolean => {
    const words = receiver?.type === 'NewExpression' && program.isGlobal(receiver.callee, 'Set') ? Node.as(receiver.arguments[0], 'ArrayExpression') : undefined;
    const isExported = program.definition(set)?.node.parent?.parent?.type === 'ExportNamedDeclaration';
    return (
        words !== undefined &&
        !isExported &&
        words.elements.every((item) => typeof program.value(item)?.value === 'string') &&
        program.reads(set).every((read) => {
            const { name, call } = Node.access(read);
            return name === 'has' && call !== undefined;
        })
    );
};

const isKey = (program: Program, key: ESTree.Node): boolean => {
    const node = Node.outer(key);
    const first = Node.argument(node, 0);
    const call = first ?? Node.argument(node, 1);
    const arity = (call?.arguments.length ?? 0) + Number(first !== undefined);
    const method = Node.as(first?.callee, 'MemberExpression');
    const collection = NATIVE.has(Node.key(method) ?? '') ? method?.object : undefined;
    const receiver = Node.as(program.origin(collection), 'NewExpression');
    const entries = Node.owner(node, 'ArrayExpression', 'elements');
    const rows = entries?.elements[0] === node ? Node.owner(entries, 'ArrayExpression', 'elements') : undefined;
    const isBuilt = (list: Node, constructor: string) => {
        const construction = Node.owner(list, 'NewExpression', 'arguments');
        return construction?.arguments[0] === list && program.isGlobal(construction?.callee, constructor);
    };
    return (
        (arity === 2 && program.is(call?.callee, KEYED)) ||
        (arity === 3 && program.is(call?.callee, KEYED_VALUES)) ||
        (program.isGlobal(receiver?.callee, 'Map', 'Set') && !(Node.key(method) === 'has' && isVocabulary(program, collection, receiver))) ||
        program.isGlobal(Node.typeName(program.annotation(collection)), 'Map', 'ReadonlyMap', 'ReadonlySet', 'Set') ||
        isBuilt(entries, 'Set') ||
        isBuilt(rows, 'Map') ||
        program.reads(program.binding(node)).some((use) => use.range[0] >= node.range[1] && isKey(program, use))
    );
};

const lengthOf = (node: Node): ESTree.Node | undefined => (Node.key(node) === 'length' ? Node.as(node, 'MemberExpression')?.object : undefined);

const checkKey = (node: ESTree.Node, program: Program) => isKey(program, node) && (countVariables(program, node) ?? 0) > 1 && { node, messageId: 'joined' as const };

// --- [COMPOSITION] ---------------------------------------------------------------------

const arrays = defineRules(import.meta.url, {
    'no-dedupe-by-index-of': {
        type: 'problem',
        description: 'Report deduplication by searching the list for each element',
        messages: { scan: { suggest: '`filter` searches the same array for each element. Index stable keys once, preserving equality and which occurrence survives' } },
        methods: ['filter'],
        call: (node, program) => {
            const [callback] = node.arguments;
            const items = node.optional ? undefined : node.callee.object;
            const [item, index, array] = Node.isCallable(callback) ? callback.params : [];
            const test = Node.as(Node.returnValue(items === undefined ? undefined : callback), 'BinaryExpression');
            const sides = test?.operator === '==' || test?.operator === '===' ? [test.left, test.right] : [];
            const search = sides.map((side) => Node.as(side, 'CallExpression')).find((side) => side !== undefined);
            const method = search?.optional === false && search.arguments.length === 1 ? Node.as(search.callee, 'MemberExpression') : undefined;
            const name = Node.key(method) ?? '';
            const isSearched =
                items !== undefined &&
                method !== undefined &&
                !method.optional &&
                sides.some((side) => side !== search && program.reads(index).includes(side)) &&
                ((program.variable(method.object) !== undefined && program.variable(method.object) === program.variable(items)) || program.reads(array).includes(method.object)) &&
                program.isArray(items);
            const [argument] = isSearched ? (search?.arguments ?? []) : [];
            const equality = SEARCH.has(name) ? Node.as(Node.returnValue(argument), 'BinaryExpression') : undefined;
            const candidates = Node.isCallable(argument) ? program.reads(argument.params[0]) : [];
            const isPair = (candidate: ESTree.Node, element: ESTree.Node): boolean =>
                (candidates.includes(candidate) && program.reads(item).includes(element)) ||
                (candidate.type === 'MemberExpression' && element.type === 'MemberExpression' && !candidate.optional && !element.optional && Node.key(candidate) !== undefined && Node.key(candidate) === Node.key(element) && isPair(candidate.object, element.object));
            const isEqual = equality?.operator === '===' && (isPair(equality.left, equality.right) || isPair(equality.right, equality.left));
            return ((IDENTITY.has(name) && argument !== undefined && program.reads(item).includes(argument)) || isEqual) && { node: node.callee, messageId: 'scan', to: name === 'indexOf' && items !== undefined ? Template.of('[...new globalThis.Set($items)]').write(program, node, { $items: items }) : undefined };
        },
    },
    'no-joined-key': {
        type: 'problem',
        description: 'Report compound keys built by joining parts into one string',
        messages: { joined: 'Joined key parts can collide. Use structural equality on the parts or a nested `Map` for identity keys' },
        check: { TemplateLiteral: (node, program) => node.expressions.length > 1 && checkKey(node, program), BinaryExpression: (node, program) => node.operator === '+' && checkKey(node, program) },
        methods: ['join'],
        call: (node, program) => {
            const parts = Node.as(program.origin(node.optional ? undefined : node.callee.object), 'ArrayExpression');
            return parts !== undefined && parts.elements.filter((part) => part !== null && program.value(part) === undefined).length > 1 && isKey(program, node) && { node, messageId: 'joined' };
        },
    },
    'no-range-by-last-index': {
        type: 'problem',
        description: 'Report deriving a possibly empty interval with the non-empty `Array.range`',
        messages: { range: { suggest: '`Array.range` includes its first element even when the last index precedes it. Iterate the source array keys or construct an array from the interval length' } },
        uses: { Array: ['range'] },
        member: (member, program) => {
            const call = Node.call(member);
            const [first, last, ...others] = call?.arguments ?? [];
            const end = Node.as(last === undefined ? undefined : Node.unwrap(last), 'BinaryExpression');
            const start = program.value(first)?.value;
            const items = lengthOf(end?.left);
            const isInterval = call?.optional === false && others.length === 0 && typeof start === 'number' && Number.isSafeInteger(start) && end?.operator === '-' && program.value(end.right)?.value === 1;
            const literalLength = program.literal(items, 'ArrayExpression')?.elements.filter((item) => item?.type !== 'SpreadElement').length;
            const tupleLength = Node.as(Node.withoutReadonly(program.annotation(items)), 'TSTupleType')?.elementTypes.filter((part) => part.type !== 'TSRestType' && part.type !== 'TSOptionalType' && (part.type !== 'TSNamedTupleMember' || !part.optional)).length;
            const condition = Node.as(Node.owner(call, 'ConditionalExpression', 'consequent')?.test, 'BinaryExpression');
            const testedItems = lengthOf(condition?.left);
            const isChecked = items !== undefined && program.variable(items) !== undefined && program.variable(testedItems) === program.variable(items) && program.isArray(items);
            const threshold = isChecked ? program.value(condition?.right)?.value : undefined;
            const least = [program.value(end?.left)?.value, literalLength, tupleLength, typeof threshold === 'number' && condition?.operator === '>' ? threshold + 1 : undefined, condition?.operator === '>=' ? threshold : undefined];
            const isFilled = typeof start === 'number' && least.some((bound) => typeof bound === 'number' && bound > start);
            return isInterval && !isFilled && { node: call, messageId: 'range', ...(start === 0 && items !== undefined && program.isArray(items) && { captures: { $items: items }, to: '[...$items.keys()]' }) };
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { arrays };
