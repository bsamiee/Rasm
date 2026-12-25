import type { ESTree, Variable } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program, Selector } from '#/ast/program';
import type { Captures } from '#/ast/templates';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const ENDS = new Map<unknown, 'first' | 'last'>([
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
const SORTS = { Array: ['sort', 'sortBy', 'sortWith'] };
const NATIVE_REDUCE = new Set(['reduce', 'reduceRight']);
const REDUCE = { Array: ['reduce', 'reduceRight'], Effect: ['reduce'], Iterable: ['reduce'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REDUCTIONS]

const choices = (value: ESTree.Node): { readonly whole: ESTree.Node; readonly others: readonly ESTree.Node[] } => {
    const held = Nodes.outer(value);
    const choice = Nodes.owner(held, 'ConditionalExpression', 'consequent') ?? Nodes.owner(held, 'ConditionalExpression', 'alternate');
    const { whole, others } = choice === undefined ? { whole: held, others: [] } : choices(choice);
    return { whole, others: choice === undefined ? others : [Nodes.unwrap(choice.consequent === held ? choice.alternate : choice.consequent), ...others] };
};

const returnedBy = (value: ESTree.Node): ESTree.Function | ESTree.ArrowFunctionExpression | undefined => {
    const { whole } = choices(value);
    const result = Nodes.owner(whole, 'ReturnStatement', 'argument');
    const block = result === undefined ? undefined : Nodes.owner(result, 'BlockStatement', 'body');
    const owner = Nodes.owner(whole, 'ArrowFunctionExpression', 'body') ?? (block?.body.at(-1) === result ? block?.parent : undefined);
    return Nodes.isCallable(owner) ? owner : undefined;
};

const reduction = (program: Program, value: ESTree.Node): ReturnType<typeof returnedBy> => {
    const callback = returnedBy(value);
    const last = Nodes.argument(callback, -1);
    const property = Nodes.owner(callback, 'Property', 'value');
    const arm = Nodes.key(property) ?? '';
    const cases = arm === 'onSome' || arm === 'onNone' ? Nodes.owner(property, 'ObjectExpression', 'properties') : undefined;
    const matched = cases !== undefined && program.property(cases, arm) === callback ? Nodes.as(cases.parent, 'CallExpression') : undefined;
    const given = Nodes.argument(value, 0);
    const isWrapped = (call: ESTree.CallExpression | undefined, selector: Selector) => (program.is(call?.callee, selector) ? call : undefined);
    const wrapper = isWrapped(matched, { Option: ['match'] }) ?? isWrapped(last, { Effect: ['map'] }) ?? isWrapped(given, { Effect: ['succeed'] });
    const isReducer = program.isNative(Nodes.argument(callback, 0)?.callee, NATIVE_REDUCE) || program.is(last?.callee, REDUCE);
    const outer = isReducer || wrapper === undefined ? undefined : reduction(program, program.result(wrapper));
    return isReducer ? callback : outer;
};

const batches = (program: Program, value: ESTree.Node): readonly ESTree.CallExpression[] => {
    const held = Nodes.outer(value);
    const member = Nodes.owner(held, 'MemberExpression', 'object');
    const call = Nodes.key(member) === 'combineAll' ? Nodes.call(member) : undefined;
    const [items, ...rest] = call?.arguments ?? [];
    const listed = Nodes.as(program.origin(items, 'unescaped'), 'ArrayExpression')?.elements;
    const isOne = listed !== undefined && listed.length < 2 && listed[0]?.type !== 'SpreadElement';
    const property = Nodes.owner(held, 'Property', 'value');
    const fields = Nodes.owner(property, 'ObjectExpression', 'properties');
    const struct = Nodes.argument(held, 0);
    const wrappers = [fields !== undefined && program.property(fields, Nodes.key(property) ?? '') === held ? [fields] : [], struct !== undefined && program.is(struct.callee, { Struct: ['makeReducer'] }) ? [struct] : []].flat();
    const next = wrappers.length === 0 ? program.reads(program.bound(held)).filter((read) => read.range[0] >= value.range[1]) : wrappers;
    return call !== undefined && items !== undefined && rest.length === 0 && !isOne ? [call] : next.flatMap((read) => batches(program, read));
};

const isAccumulator = (program: Program, { variable, field, source, record, others, reduce }: { readonly variable: Variable; readonly field: string | undefined; readonly source: ESTree.Node; readonly record: ESTree.Node | undefined; readonly others: readonly ESTree.Node[]; readonly reduce: Site }): boolean =>
    variable.references.every((reference) => {
        const { identifier } = reference;
        const member = field === undefined ? undefined : Nodes.owner(identifier, 'MemberExpression', 'object');
        const use = member ?? identifier;
        const property = Nodes.owner(use, 'Property', 'value');
        const readsOther = member !== undefined && ![undefined, field].includes(Nodes.key(member));
        const isForwarded = property !== undefined && record !== undefined && Nodes.key(property) === Nodes.key(Nodes.closest(source, Nodes.is('Property'))) && property.parent.type === 'ObjectExpression' && reduction(program, property.parent) === reduce;
        const spreadsRecord = field !== undefined && record !== undefined && Nodes.owner(use, 'SpreadElement', 'argument')?.parent === record;
        return reference.init || (!reference.isWrite() && (use === source || others.includes(use) || readsOther || spreadsRecord || isForwarded));
    });

const growing = (program: Program, node: ESTree.SpreadElement): boolean => {
    const list = Nodes.as(node.parent, 'ArrayExpression');
    const property = Nodes.owner(list, 'Property', 'value');
    const key = Nodes.key(property);
    const record = key === undefined ? undefined : Nodes.owner(property, 'ObjectExpression', 'properties');
    const isLast = record === undefined || property === undefined || record.properties.every((held) => held.range[0] <= property.range[0] || (held.type === 'Property' && Nodes.key(held) !== undefined && Nodes.key(held) !== key));
    const isGrown = list !== undefined && list.elements.length > 1 && list.elements.every((element) => element !== null) && isLast;
    const returned = record ?? list;
    const reduce = isGrown && returned !== undefined ? reduction(program, returned) : undefined;
    const [accumulator] = reduce?.params ?? [];
    const source = Nodes.unwrap(node.argument);
    const base = source.type === 'MemberExpression' && !source.optional ? source.object : source;
    const variable = base.type === 'Identifier' && reduce !== undefined ? program.variable(base) : undefined;
    const isParameter = program.definition(variable)?.name === accumulator;
    const isField = key !== undefined && source.type === 'MemberExpression' && Nodes.key(source) === key && accumulator?.type === 'Identifier' && isParameter;
    const isUnpacked = key !== undefined && source.type === 'Identifier' && Nodes.as(accumulator, 'ObjectPattern')?.properties.some((held) => held.type === 'Property' && Nodes.key(held) === key && held.value === program.definition(variable)?.name) === true;
    const isWhole = record === undefined && source.type === 'Identifier' && isParameter;
    const others = returned === undefined ? [] : choices(returned).others;
    return (
        variable !== undefined &&
        (isField || isUnpacked || isWhole) &&
        others.every((other) => isWhole && program.variable(other) === variable) &&
        !(isWhole && program.isNative(Nodes.as(reduce?.parent, 'CallExpression')?.callee, NATIVE_REDUCE)) &&
        isAccumulator(program, { variable, field: isField ? key : undefined, source, record, others, reduce })
    );
};

// --- [LENGTHS]

const isBounded = (program: Program, node: ESTree.Node, seen: ReadonlySet<ESTree.Node> = new Set()): boolean => {
    const origin = program.origin(node);
    const next = (held: ESTree.Node): boolean => origin !== undefined && isBounded(program, held, new Set([...seen, origin]));
    const tuple = Nodes.as(Nodes.mutable(program.annotation(node)), 'TSTupleType');
    const mapped = Nodes.receiver(origin, 'map');
    return (
        origin !== undefined &&
        !seen.has(origin) &&
        (Nodes.as(origin, 'ArrayExpression')?.elements.every((item) => item?.type !== 'SpreadElement' || next(item.argument)) === true || tuple?.elementTypes.every((part) => (part.type === 'TSNamedTupleMember' ? part.elementType : part).type !== 'TSRestType') === true || (mapped !== undefined && next(mapped)))
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const passes = defineRules(import.meta.url, {
    'no-growing-array-in-reduce': {
        type: 'problem',
        description: 'Report copying the same growing array on successive reducer steps',
        messages: { growing: 'Extending this array copies all earlier entries. Keep a `Chunk` during the reduction and convert after it', concat: 'Reducing by array concatenation copies all earlier batches at each step. Flatten the batches once' },
        check: {
            Program: (_, program) => [...new Set(program.members({ Array: ['makeReducerConcat', 'getReadonlyReducerConcat'] }).flatMap((callee) => batches(program, Nodes.call(callee) ?? callee)))].map((node) => ({ node, messageId: 'concat' })),
            CallExpression: (node, program) => {
                const receiver = node.arguments.length === 0 ? undefined : Nodes.as(Nodes.receiver(node, 'concat'), 'Identifier');
                const callback = receiver === undefined ? undefined : reduction(program, node);
                const call = Nodes.as(callback?.parent, 'CallExpression');
                const seed = call?.arguments.at(call.arguments[0] === callback ? 1 : -2);
                const variable = program.variable(receiver);
                const isGrown = seed !== undefined && program.isArray(seed) && variable !== undefined && program.definition(variable)?.name === callback?.params[0];
                return isGrown && choices(node).others.every((value) => program.variable(value) === variable) && { node, messageId: 'growing' };
            },
            SpreadElement: (node, program) => growing(program, node) && { node, messageId: 'growing' },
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
            CallExpression: (node, program) => {
                const { callee } = node;
                const native = callee.type === 'MemberExpression' && !node.optional && !callee.optional ? callee : undefined;
                const method = Nodes.key(native) ?? '';
                const operation = callee.type === 'CallExpression' && node.arguments.length === 1 ? callee.callee : callee;
                const isMapped = program.is(operation, { Array: ['map'] });
                const isSorted = program.is(operation, SORTS);
                const isCopied = isSorted || method === 'toSorted';
                const spreads = node.arguments.filter((argument) => argument.type === 'SpreadElement');
                const isExtreme = (method === 'min' || method === 'max') && program.isGlobal(native?.object, 'Math') && spreads.some(({ argument }) => !isBounded(program, argument));

                const value = isMapped || isCopied || method === 'map' ? Nodes.outer(node) : undefined;
                const result = value && Nodes.outer(program.result(value));
                const next = value === undefined || result === undefined ? undefined : (program.next(value) ?? (result === value ? undefined : program.next(result)));
                const flow = Nodes.owner(value, 'CallExpression', 'arguments');
                const flowed = isMapped && program.is(flow?.callee, { Function: ['flow'] }) ? flow?.arguments.find((_, position) => flow.arguments[position - 1] === value) : undefined;
                const { module, name = '' } = program.member(flowed ?? next?.callee) ?? {};
                const isCollected = module === 'Array' && name === 'getSuccesses';

                const access = isCopied ? Nodes.owner(result, 'MemberExpression', 'object') : undefined;
                const count = program.value(next?.rest[0])?.value;
                const index = access?.computed === true ? program.value(access.property)?.value : undefined;
                const position = index ?? (next?.callee === access && Nodes.key(access) === 'at' ? count : undefined);
                const picked = module === 'Array' && (!['take', 'takeRight'].includes(name) || count === 1) ? name : undefined;
                const edge = isCopied ? ENDS.get(typeof position === 'number' || position === '0' ? position : picked) : undefined;
                const isNative = native !== undefined && (edge !== undefined || (isCollected && method === 'map')) && program.isArray(native.object);
                return [
                    isExtreme && { node, messageId: 'extreme', data: { name: method } },
                    edge !== undefined && (isSorted || isNative) && { node, messageId: 'sorted', data: { edge } },
                    isCollected && (isMapped || (method === 'map' && isNative)) && { node, messageId: 'resultPass', to: Edits.rewrite(program, next?.node, { 'Array.getSuccesses(Array.map($items, $project))': 'Array.filterMap($items, $project)' }) },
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
                when: ({ $key, $mapped }: Captures, program: Program) => program.runsEffect && $mapped !== undefined && (parameters !== '$value') === program.reads($key).some((read) => Nodes.contains($mapped, read)),
            })),
        ),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { passes };
