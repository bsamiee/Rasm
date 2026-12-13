import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENDS = new Map<number | string, 'first' | 'last'>([
    [0, 'first'],
    ['0', 'first'],
    [-1, 'last'],
    ['head', 'first'],
    ['headNonEmpty', 'first'],
    ['last', 'last'],
    ['lastNonEmpty', 'last'],
    ['take', 'first'],
    ['takeRight', 'last'],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const wrappedValue = (node: ESTree.Node): ESTree.Node => {
    const { parent } = node;
    return parent !== null && Nodes.unwrap(parent) === Nodes.unwrap(node) ? wrappedValue(parent) : node;
};

const fixed = (sourceCode: SourceCode, node: ESTree.Node, seen: ReadonlySet<ESTree.Node>): boolean => {
    const origin = Scopes.origin(sourceCode, node);
    const stated = Scopes.definition(Scopes.resolve(sourceCode, node))?.name.typeAnnotation?.typeAnnotation;
    const tuple = stated?.type === 'TSTypeOperator' && stated.operator === 'readonly' ? stated.typeAnnotation : stated;
    return (
        origin !== undefined &&
        !seen.has(origin) &&
        ((origin.type === 'ArrayExpression' && origin.elements.every((item) => item?.type !== 'SpreadElement' || fixed(sourceCode, item.argument, new Set([...seen, origin])))) ||
            (tuple?.type === 'TSTupleType' && tuple.elementTypes.every((part) => part.type !== 'TSRestType' && (part.type !== 'TSNamedTupleMember' || part.elementType.type !== 'TSRestType'))) ||
            (origin.type === 'CallExpression' && origin.callee.type === 'MemberExpression' && Nodes.key(origin.callee) === 'map' && fixed(sourceCode, origin.callee.object, new Set([...seen, origin]))))
    );
};

const projection = (sourceCode: SourceCode, expression: ESTree.Node, reads: ReadonlySet<ESTree.Node>, primitives: boolean): boolean => {
    const node = Nodes.unwrap(expression);
    return (
        reads.has(node) ||
        Scopes.value(sourceCode, node) !== undefined ||
        (node.type === 'ArrayExpression' && node.elements.every((item) => item !== null && projection(sourceCode, item, reads, primitives))) ||
        (primitives && node.type === 'BinaryExpression' && node.operator === '+' && projection(sourceCode, node.left, reads, primitives) && projection(sourceCode, node.right, reads, primitives))
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noTwoPassArray = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a temporary array or copied sort that can be avoided by a single traversal',
    messages: {
        eager: 'Adjacent filter and map passes allocate an intermediate array. Use an iterator or a single flatMap where callback order permits',
        sorted: 'A copied sort only reads its {{edge}} element. Select the extreme in one pass, keeping the {{edge}} item on ties and preserving the empty result',
        twoPass: 'Mapping to `Option` and collecting with `Array.getSomes` walks the list twice. Use `Array.filterMap` with a `Result` mapper',
        resultPass: 'Use `Array.filterMap` to map and collect successful results in one traversal',
        iterator: 'The constructor accepts an iterable. Map the source iterator directly',
        extreme: 'Spreading an unbounded iterable into `Math.{{name}}` can exceed the call argument limit. Fold it with the corresponding numeric reducer',
    },
    check: {
        CallExpression: (node, { sourceCode }) => {
            const { callee } = node;
            const method = callee.type === 'MemberExpression' && !node.optional && !callee.optional ? Nodes.key(callee) : undefined;
            const inner = callee.type === 'MemberExpression' && (method === 'map' || method === 'filter') ? Nodes.unwrap(callee.object) : undefined;
            const first = inner?.type === 'CallExpression' && !inner.optional && inner.callee.type === 'MemberExpression' && !inner.callee.optional ? inner.callee : undefined;
            const needsArray =
                first !== undefined &&
                inner?.type === 'CallExpression' &&
                [inner, node].some(({ arguments: args }) => {
                    const [callback] = args;
                    return args.length !== 1 || (Nodes.isCallable(callback) && (callback.params.length >= 3 || callback.params.some((param) => param.type === 'RestElement')));
                });
            const eager = first !== undefined && !needsArray && Nodes.key(first) === (method === 'map' ? 'filter' : 'map') && Scopes.array(sourceCode, first.object);
            const member = Members.of(sourceCode, callee.type === 'CallExpression' && node.arguments.length === 1 ? callee.callee : callee);
            const mapped = member?.module === 'Array' && member.name === 'map';
            const sorted = member?.module === 'Array' && (member.name === 'sort' || member.name === 'sortBy' || member.name === 'sortWith');
            const copied = sorted || method === 'toSorted';
            const extreme =
                (method === 'min' || method === 'max') && callee.type === 'MemberExpression' && node.arguments.some((arg) => arg.type === 'SpreadElement') && Scopes.isGlobal(sourceCode, callee.object, 'Math') && node.arguments.some((arg) => arg.type === 'SpreadElement' && !fixed(sourceCode, arg.argument, new Set()));
            const value = mapped || copied || method === 'map' ? wrappedValue(node) : undefined;
            const parent = value?.parent;
            const result = value === undefined ? undefined : wrappedValue(Pipes.result(sourceCode, value));
            const next = value === undefined ? undefined : (Pipes.next(sourceCode, value) ?? (result !== undefined && result !== value ? Pipes.next(sourceCode, result) : undefined));
            const flow = mapped && parent?.type === 'CallExpression' && Members.is(sourceCode, parent.callee, { Function: ['flow'] }) ? parent.arguments : undefined;
            const flowed = flow?.[1 + (flow.entries().find(([, arg]) => arg === value)?.[0] ?? flow.length)];
            const access = copied && result?.parent?.type === 'MemberExpression' && result.parent.object === result ? result.parent : undefined;
            const index = access?.computed === true ? Scopes.value(sourceCode, access.property)?.value : undefined;
            const read = Members.of(sourceCode, flowed ?? next?.callee);
            const collect = read?.module === 'Array' && (read.name === 'getSomes' || read.name === 'getSuccesses') ? read.name : undefined;
            const at = next?.callee === access && Nodes.key(access) === 'at' ? Scopes.value(sourceCode, next?.rest[0])?.value : undefined;
            const select = read?.module === 'Array' && (!['take', 'takeRight'].includes(read.name) || Scopes.value(sourceCode, next?.rest[0])?.value === 1) ? read.name : undefined;
            const position = index ?? at;
            const edge = ENDS.get(typeof position === 'number' || position === '0' ? position : (select ?? ''));
            const native = callee.type === 'MemberExpression' && ((edge !== undefined && copied) || (collect !== undefined && method === 'map')) && Scopes.array(sourceCode, callee.object);
            return (
                (eager ? [{ node, messageId: 'eager' }] : undefined) ??
                (extreme ? [{ node, messageId: 'extreme', data: { name: method } }] : undefined) ??
                (edge !== undefined && (sorted || (copied && native)) ? [{ node, messageId: 'sorted', data: { edge } }] : undefined) ??
                (collect !== undefined && (mapped || (method === 'map' && native)) ? [{ node, messageId: collect === 'getSomes' ? 'twoPass' : 'resultPass' }] : [])
            );
        },
        NewExpression: ({ callee, arguments: args }, { sourceCode }) => {
            const [input] = args;
            const mapped = args.length === 1 && input !== undefined ? Nodes.unwrap(input) : undefined;
            const mapper = mapped?.type === 'CallExpression' && mapped.arguments.length === 1 ? mapped.arguments[0] : undefined;
            const spread =
                mapped?.type === 'CallExpression' &&
                !mapped.optional &&
                mapped.callee.type === 'MemberExpression' &&
                !mapped.callee.optional &&
                Nodes.key(mapped.callee) === 'map' &&
                mapped.callee.object.type === 'ArrayExpression' &&
                mapped.callee.object.elements.length === 1 &&
                mapped.callee.object.elements[0]?.type === 'SpreadElement'
                    ? mapped.callee.object.elements[0]
                    : undefined;
            const map = spread !== undefined && Scopes.isGlobal(sourceCode, callee, 'Map');
            const selecting = spread !== undefined && mapper?.type === 'ArrowFunctionExpression' && !mapper.async && mapper.params.length <= 2 && mapper.params.every((param) => param.type === 'Identifier') && (map || Scopes.isGlobal(sourceCode, callee, 'Set'));
            const made = Scopes.origin(sourceCode, selecting ? spread.argument : undefined);
            const values = made?.type === 'NewExpression' && Scopes.isGlobal(sourceCode, made.callee, 'Set') ? made.arguments[0] : made;
            const primitives = values?.type === 'ArrayExpression' && values.elements.every((item) => item !== null && Scopes.value(sourceCode, item) !== undefined);
            const body = selecting ? Nodes.returned(mapper) : undefined;
            return selecting && mapped !== undefined && body !== undefined && (!map || Nodes.unwrap(body).type === 'ArrayExpression') && projection(sourceCode, body, new Set(mapper.params.flatMap((param) => Scopes.reads(Scopes.declared(sourceCode, param)))), primitives) ? [{ node: mapped, messageId: 'iterator' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noTwoPassArray };
