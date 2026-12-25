import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import type { Captures } from '#/ast/templates';
import { Rule } from '#/rule';

// --- [VALUES] --------------------------------------------------------------------------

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

const REDUCE = new Set(['reduce', 'reduceRight']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const returnedBy = (value: ESTree.Node): ESTree.ArrowFunctionExpression | ESTree.Function | undefined => {
    const held = Nodes.outer(value);
    const { parent } = held;
    const block = parent?.type === 'ReturnStatement' && parent.parent.type === 'BlockStatement' && parent.parent.body.at(-1) === parent ? parent.parent.parent : undefined;
    const owner = Nodes.isCallable(parent) && parent.body === held ? parent : block;
    const choice = parent?.type === 'ConditionalExpression' && parent.test !== held ? returnedBy(parent) : undefined;
    return Nodes.isCallable(owner) ? owner : choice;
};

const alternatives = (value: ESTree.Node): readonly ESTree.Node[] => {
    const held = Nodes.outer(value);
    const { parent } = held;
    return parent?.type === 'ConditionalExpression' && parent.test !== held ? [Nodes.unwrap(parent.consequent === held ? parent.alternate : parent.consequent), ...alternatives(parent)] : [];
};

const reduction = (sourceCode: SourceCode, value: ESTree.Node): ReturnType<typeof returnedBy> => {
    const { parent } = value;
    const callback = returnedBy(value);
    const owner = callback?.parent;
    const call = owner?.type === 'CallExpression' && owner.arguments.at(-1) === callback ? owner : undefined;
    const arm = Nodes.key(owner);
    const branch =
        owner?.type === 'Property' &&
        owner.value === callback &&
        (arm === 'onSome' || arm === 'onNone') &&
        owner.parent.type === 'ObjectExpression' &&
        Scopes.property(sourceCode, owner.parent, arm) === callback &&
        owner.parent.parent.type === 'CallExpression' &&
        Members.is(sourceCode, owner.parent.parent.callee, { Option: ['match'] })
            ? owner.parent.parent
            : undefined;
    const mapped = call !== undefined && Members.is(sourceCode, call.callee, { Effect: ['map'] }) ? call : undefined;
    const succeeded = parent?.type === 'CallExpression' && parent.arguments[0] === value && Members.is(sourceCode, parent.callee, { Effect: ['succeed'] }) ? parent : undefined;
    const wrapper = branch ?? mapped ?? succeeded;
    const native = owner?.type === 'CallExpression' && owner.arguments[0] === callback && Scopes.native(sourceCode, owner.callee, REDUCE);
    return (native || Members.is(sourceCode, call?.callee, { Array: ['reduce', 'reduceRight'], Effect: ['reduce'], Iterable: ['reduce'] }) ? callback : undefined) ?? (wrapper === undefined ? undefined : reduction(sourceCode, Pipes.result(sourceCode, wrapper)));
};

const bulkReads = (sourceCode: SourceCode, value: ESTree.Node): readonly ESTree.CallExpression[] => {
    const held = Nodes.outer(value);
    const { parent } = held;
    const bulk = parent?.type === 'MemberExpression' && parent.object === held && Nodes.key(parent) === 'combineAll' ? Nodes.call(parent) : undefined;
    const key = Nodes.key(parent);
    const fields = parent?.type === 'Property' && parent.value === held && key !== undefined && parent.parent.type === 'ObjectExpression' && Scopes.property(sourceCode, parent.parent, key) === held ? parent.parent : undefined;
    const struct = parent?.type === 'CallExpression' && parent.arguments[0] === held && Members.is(sourceCode, parent.callee, { Struct: ['makeReducer'] }) ? parent : undefined;
    const wrapper = fields ?? struct;
    const input = Scopes.origin(sourceCode, bulk?.arguments[0], 'unescaped');
    const singleBatch = input?.type === 'ArrayExpression' && input.elements.length < 2 && input.elements[0]?.type !== 'SpreadElement';
    const next = wrapper === undefined ? Scopes.reads(Scopes.bound(sourceCode, held)).filter((read) => read.range[0] >= value.range[1]) : [wrapper];
    return bulk?.arguments.length === 1 && !singleBatch ? [bulk] : next.flatMap((read) => bulkReads(sourceCode, read));
};
const fixed = (sourceCode: SourceCode, node: ESTree.Node, seen: ReadonlySet<ESTree.Node>): boolean => {
    const origin = Scopes.origin(sourceCode, node);
    const tuple = Nodes.mutable(Scopes.annotation(sourceCode, node));
    return (
        origin !== undefined &&
        !seen.has(origin) &&
        ((origin.type === 'ArrayExpression' && origin.elements.every((item) => item?.type !== 'SpreadElement' || fixed(sourceCode, item.argument, new Set([...seen, origin])))) ||
            (tuple?.type === 'TSTupleType' && tuple.elementTypes.every((part) => part.type !== 'TSRestType' && (part.type !== 'TSNamedTupleMember' || part.elementType.type !== 'TSRestType'))) ||
            (origin.type === 'CallExpression' && origin.callee.type === 'MemberExpression' && Nodes.key(origin.callee) === 'map' && fixed(sourceCode, origin.callee.object, new Set([...seen, origin]))))
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const passes = Rule.family(import.meta.url, {
    'no-growing-array-in-reduce': {
        type: 'problem',
        description: 'Report copying the same growing array on successive reducer steps',
        messages: { growing: 'Extending this array copies all earlier entries. Keep a `Chunk` during the reduction and convert after it', concat: 'Reducing by array concatenation copies all earlier batches at each step. Flatten the batches once' },
        check: {
            Program: (_, { sourceCode }) =>
                [
                    ...new Set(
                        Members.uses(sourceCode, { Array: ['makeReducerConcat', 'getReadonlyReducerConcat'] }).flatMap((callee) => {
                            const made = Nodes.call(callee);
                            return made === undefined ? [] : bulkReads(sourceCode, made);
                        }),
                    ),
                ].map((node) => ({ node, messageId: 'concat' })),
            CallExpression: (node, { sourceCode }) => {
                const receiver = node.callee.type === 'MemberExpression' && Nodes.key(node.callee) === 'concat' && node.arguments.length > 0 ? node.callee.object : undefined;
                const callback = receiver?.type === 'Identifier' ? reduction(sourceCode, node) : undefined;
                const call = callback?.parent;
                const seed = call?.type === 'CallExpression' ? call.arguments.at(call.arguments[0] === callback ? 1 : -2) : undefined;
                const variable = receiver === undefined ? undefined : Scopes.resolve(sourceCode, receiver);
                return seed !== undefined && Scopes.array(sourceCode, seed) && variable !== undefined && Scopes.definition(variable)?.name === callback?.params[0] && alternatives(node).every((value) => Scopes.resolve(sourceCode, value) === variable) ? [{ node, messageId: 'growing' }] : [];
            },
            SpreadElement: (node, { sourceCode }) => {
                const { parent } = node;
                const expanding = parent.type === 'ArrayExpression' && parent.elements.length > 1 && parent.elements.every((element) => element !== null) ? parent : undefined;
                const property = expanding?.parent;
                const key = Nodes.key(property);
                const record = property?.type === 'Property' && key !== undefined && property.value === parent && property.parent.type === 'ObjectExpression' ? property.parent : undefined;
                const untouched = record === undefined || (property !== undefined && record.properties.every((held) => held.range[0] <= property.range[0] || (held.type === 'Property' && Nodes.key(held) !== undefined && Nodes.key(held) !== key)));
                const reduce = expanding !== undefined && untouched ? reduction(sourceCode, record ?? expanding) : undefined;
                const [acc] = reduce?.params ?? [];
                const source = Nodes.unwrap(node.argument);
                const base = source.type === 'MemberExpression' && !source.optional ? source.object : source;
                const variable = acc === undefined || base.type !== 'Identifier' ? undefined : Scopes.resolve(sourceCode, base);
                const definition = Scopes.definition(variable);
                const direct = key !== undefined && acc?.type === 'Identifier' && source.type === 'MemberExpression' && Nodes.key(source) === key && definition?.name === acc;
                const unpacked = key !== undefined && acc?.type === 'ObjectPattern' && source.type === 'Identifier' && definition !== undefined && acc.properties.some((held) => held.type === 'Property' && Nodes.key(held) === key && held.value === definition.name);
                const whole = record === undefined && source.type === 'Identifier' && acc !== undefined && definition?.name === acc;
                const isNative = whole && reduce?.parent.type === 'CallExpression' && Scopes.native(sourceCode, reduce.parent.callee, REDUCE);
                const returned = record ?? expanding;
                const choices = returned === undefined ? [] : alternatives(returned);
                const retains = choices.every((alternate) => whole && Scopes.resolve(sourceCode, alternate) === variable);
                return retains &&
                    !isNative &&
                    (direct || unpacked || whole) &&
                    variable?.references.every((reference) => {
                        const { identifier, init } = reference;
                        const use = direct && identifier.parent.type === 'MemberExpression' && identifier.parent.object === identifier ? identifier.parent : identifier;
                        const own = use.parent;
                        const otherField = direct && use !== identifier && Nodes.key(use) !== undefined && Nodes.key(use) !== key;
                        const spreadsRecord = direct && use === identifier && own.type === 'SpreadElement' && own.parent === record;
                        const forwarded = key !== undefined && own.type === 'Property' && own.value === use && Nodes.key(own) === key && own.parent.type === 'ObjectExpression' && reduction(sourceCode, own.parent) === reduce;
                        return init || (!reference.isWrite() && (use === source || choices.includes(use) || otherField || spreadsRecord || forwarded));
                    }) === true
                    ? [{ node, messageId: 'growing' }]
                    : [];
            },
        },
    },
    'no-two-pass-array': {
        type: 'problem',
        description: 'Report a temporary array or copied sort that can be avoided by a single traversal',
        messages: {
            sorted: 'A copied sort only reads its {{edge}} element. Select the extreme in one pass, keeping the {{edge}} item on ties and preserving the empty result',
            unboxed: { fix: 'The `Option` turns into a `Result` only to be dropped. Collect the projection with `Array.getSomes`' },
            resultPass: { fix: 'Use `Array.filterMap` to map and collect successful results in one traversal' },
            extreme: 'Spreading an unbounded iterable into `Math.{{name}}` can exceed the call argument limit. Fold it with the corresponding numeric reducer',
        },
        templates: [{ messageId: 'unboxed', from: 'Array.filterMap($items, ($item) => Result.fromOption($option, Function.constVoid))', to: 'Array.getSomes(Array.map($items, ($item) => $option))' }],
        check: {
            CallExpression: (node, { sourceCode }) => {
                const { callee } = node;
                const method = callee.type === 'MemberExpression' && !node.optional && !callee.optional ? Nodes.key(callee) : undefined;
                const member = Members.of(sourceCode, callee.type === 'CallExpression' && node.arguments.length === 1 ? callee.callee : callee);
                const mapped = member?.module === 'Array' && member.name === 'map';
                const sorted = member?.module === 'Array' && (member.name === 'sort' || member.name === 'sortBy' || member.name === 'sortWith');
                const copied = sorted || method === 'toSorted';
                const extreme =
                    (method === 'min' || method === 'max') &&
                    callee.type === 'MemberExpression' &&
                    node.arguments.some((arg) => arg.type === 'SpreadElement') &&
                    Scopes.isGlobal(sourceCode, callee.object, 'Math') &&
                    node.arguments.some((arg) => arg.type === 'SpreadElement' && !fixed(sourceCode, arg.argument, new Set()));
                const value = mapped || copied || method === 'map' ? Nodes.outer(node) : undefined;
                const parent = value?.parent;
                const result = value === undefined ? undefined : Nodes.outer(Pipes.result(sourceCode, value));
                const next = value === undefined ? undefined : (Pipes.next(sourceCode, value) ?? (result !== undefined && result !== value ? Pipes.next(sourceCode, result) : undefined));
                const flow = mapped && parent?.type === 'CallExpression' && Members.is(sourceCode, parent.callee, { Function: ['flow'] }) ? parent.arguments : undefined;
                const flowed = flow?.[1 + (flow.entries().find(([, arg]) => arg === value)?.[0] ?? flow.length)];
                const access = copied && result?.parent?.type === 'MemberExpression' && result.parent.object === result ? result.parent : undefined;
                const index = access?.computed === true ? Scopes.value(sourceCode, access.property)?.value : undefined;
                const read = Members.of(sourceCode, flowed ?? next?.callee);
                const collects = read?.module === 'Array' && read.name === 'getSuccesses';
                const at = next?.callee === access && Nodes.key(access) === 'at' ? Scopes.value(sourceCode, next?.rest[0])?.value : undefined;
                const select = read?.module === 'Array' && (!['take', 'takeRight'].includes(read.name) || Scopes.value(sourceCode, next?.rest[0])?.value === 1) ? read.name : undefined;
                const position = index ?? at;
                const edge = ENDS.get(typeof position === 'number' || position === '0' ? position : (select ?? ''));
                const native = callee.type === 'MemberExpression' && ((edge !== undefined && copied) || (collects && method === 'map')) && Scopes.array(sourceCode, callee.object);
                return [
                    extreme ? [{ node, messageId: 'extreme', data: { name: method } }] : [],
                    edge !== undefined && (sorted || (copied && native)) ? [{ node, messageId: 'sorted', data: { edge } }] : [],
                    collects && (mapped || (method === 'map' && native)) ? [{ node, messageId: 'resultPass', to: Edits.rewrite(sourceCode, next?.node, { 'Array.getSuccesses(Array.map($items, $project))': 'Array.filterMap($items, $project)' }) }] : [],
                ];
            },
        },
    },
    'no-rebuilt-record': {
        type: 'suggestion',
        description: 'Report a record taken apart into entries only to replace each value under its own key',
        messages: { rebuilt: { fix: 'Every key returns unchanged. Replace the values with `Record.map`, whose callback takes the value and its key' } },
        templates: ['Record.fromEntries(Record.toEntries($record).map($entry))', 'Record.fromEntries(Array.map(Record.toEntries($record), $entry))', 'globalThis.Object.fromEntries(globalThis.Object.entries($record).map($entry))'].flatMap((from) =>
            ['$value', '$value, $key'].map((parameters) => ({
                messageId: 'rebuilt' as const,
                from: from.replace('$entry', '([$key, $value]) => [$key, $mapped]'),
                to: `Record.map($record, (${parameters}) => $mapped)`,
                when: ({ $key, $mapped }: Captures, sourceCode: SourceCode) => Members.imported(sourceCode) && $mapped !== undefined && (parameters !== '$value') === Scopes.reads(Scopes.declared(sourceCode, $key)).some((read) => Nodes.contains($mapped, read)),
            })),
        ),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { passes };
