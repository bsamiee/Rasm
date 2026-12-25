import type { ESTree } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Nodes } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const ENDS = new Map<unknown, 'first' | 'last'>([
    [0, 'first'],
    ['0', 'first'],
    [-1, 'last'],
]);
const READERS: Partial<Record<string, 'first' | 'last'>> = { head: 'first', headNonEmpty: 'first', last: 'last', lastNonEmpty: 'last', take: 'first', takeRight: 'last' };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REDUCTIONS]

const ending = (callback: ESTree.Node | null | undefined): ESTree.Node | null | undefined => {
    const body = Nodes.isCallable(callback) ? callback.body : undefined;
    return body?.type === 'BlockStatement' ? Nodes.as(body.body.at(-1), 'ReturnStatement')?.argument : body;
};

const outcomes = (program: Program, value: ESTree.Node | null | undefined): readonly (readonly ESTree.Node[])[] => {
    const choices = Nodes.choices(value);
    const nested = choices.flatMap((choice) => {
        const { callee, subject, rest = [] } = program.made(choice) ?? {};
        const arms = program.is(callee, { Option: ['match'] }) ? ['onNone', 'onSome'].map((arm) => ending(program.property(rest[0], arm))) : [];
        const mapped = program.is(callee, { Effect: ['map'] }) ? ending(rest[0]) : undefined;
        return [...arms, mapped, program.is(callee, { Effect: ['succeed'] }) ? subject : undefined];
    });
    return choices.length === 0 ? [] : [choices, ...nested.flatMap((next) => outcomes(program, next))];
};

const growths = (program: Program, callback: ESTree.Node | undefined, seed: ESTree.Node | undefined, isNative: boolean): readonly ESTree.Node[] => {
    const [accumulator] = Nodes.isCallable(callback) ? callback.params : [];
    const groups = outcomes(program, ending(callback));
    const whole = accumulator?.type === 'Identifier' ? program.variable(accumulator) : undefined;
    const records = groups.flatMap((group) => (group.length === 1 && group[0]?.type === 'ObjectExpression' ? [group[0]] : []));
    const isWhole = (node: ESTree.Node | null | undefined): boolean => whole !== undefined && program.variable(node) === whole;

    const joined = groups.flatMap((group) => group.filter((value) => Nodes.as(value, 'CallExpression')?.arguments.length !== 0 && isWhole(Nodes.receiver(value, 'concat')) && seed !== undefined && program.isArray(seed) && group.every((other) => other === value || isWhole(other))));
    const copied = groups.flatMap((group) => group.flatMap((value) => (isNative || group.some((other) => other !== value && !isWhole(other)) ? [] : [{ list: value, key: undefined, record: undefined, others: group }])));
    const fields = records.flatMap((record) =>
        record.properties.flatMap((property, position) => {
            const key = Nodes.key(property);
            const isLast = record.properties.slice(position + 1).every((later) => later.type === 'Property' && ![undefined, key].includes(Nodes.key(later)));
            return property.type === 'Property' && key !== undefined && isLast ? [{ list: property.value, key, record, others: [] }] : [];
        }),
    );
    const spreads = [...copied, ...fields].flatMap(({ list, key, record, others }) => {
        const elements = Nodes.as(list, 'ArrayExpression')?.elements ?? [];
        const unpacked = Nodes.as(accumulator, 'ObjectPattern')?.properties.find((property) => property.type === 'Property' && key !== undefined && Nodes.key(property) === key);
        const variable = whole ?? program.variable(Nodes.as(unpacked, 'Property')?.value);
        const isOnly = (source: ESTree.Node): boolean =>
            variable?.references.every((reference) => {
                const { member, name } = whole === undefined || key === undefined ? { member: undefined, name: '' } : Nodes.access(reference.identifier);
                const use = member ?? reference.identifier;
                const property = Nodes.owner(use, 'Property', 'value');
                const isForwarded = key !== undefined && Nodes.key(property) === key && records.some((held) => held === property?.parent);
                const isCopied = whole !== undefined && record !== undefined && Nodes.owner(use, 'SpreadElement', 'argument')?.parent === record;
                return reference.init || (!reference.isWrite() && (use === source || others.some((other) => other === use) || (member !== undefined && name !== '' && name !== key) || isCopied || isForwarded));
            }) === true;
        return elements.length < 2 || elements.includes(null)
            ? []
            : elements
                  .filter((element) => element?.type === 'SpreadElement')
                  .filter(({ argument }) => {
                      const source = Nodes.unwrap(argument);
                      const isField = source.type === 'MemberExpression' && !source.optional && Nodes.key(source) === key && isWhole(source.object);
                      return (key === undefined || whole === undefined ? variable !== undefined && program.variable(source) === variable : isField) && isOnly(source);
                  });
    });
    return [...joined, ...spreads];
};

const batches = (program: Program, value: ESTree.Node): readonly ESTree.CallExpression[] => {
    const held = Nodes.outer(value);
    const { name, call } = Nodes.access(held);
    const items = name === 'combineAll' ? Nodes.sole(call?.arguments) : undefined;
    const listed = program.literal(items, 'ArrayExpression')?.elements;
    const isOne = listed !== undefined && listed.length < 2 && listed[0]?.type !== 'SpreadElement';
    const property = Nodes.owner(held, 'Property', 'value');
    const fields = Nodes.owner(property, 'ObjectExpression', 'properties');
    const struct = Nodes.argument(held, 0);
    const wrappers = [fields !== undefined && program.property(fields, Nodes.key(property) ?? '') === held && fields, program.is(struct?.callee, { Struct: ['makeReducer'] }) && struct].flatMap((wrapper) => (typeof wrapper === 'object' ? [wrapper] : []));
    const next = wrappers.length === 0 ? program.reads(program.bound(held)).filter((read) => read.range[0] >= value.range[1]) : wrappers;
    return call !== undefined && items !== undefined && !isOne ? [call] : next.flatMap((read) => batches(program, read));
};

// --- [TRAVERSALS]

const consumed = (program: Program, node: ESTree.Node) => {
    const value = Nodes.outer(node);
    const result = Nodes.outer(program.result(value));
    const next = program.next(value) ?? (result === value ? undefined : program.next(result));
    const flow = Nodes.owner(value, 'CallExpression', 'arguments');
    const flowed = program.is(flow?.callee, { Function: ['flow'] }) ? flow?.arguments.find((_, position) => flow.arguments[position - 1] === value) : undefined;
    return { result, next, isCollected: program.is(next?.callee ?? flowed, { Array: ['getSuccesses'] }) };
};

const sorted = (program: Program, node: ESTree.Node) => {
    const { result, next } = consumed(program, node);
    const { member, name, call } = Nodes.access(result);
    const count = program.value(next?.rest[0])?.value;
    const at = name === 'at' ? program.value(call?.arguments[0])?.value : undefined;
    const index = member?.computed === true ? program.value(member.property)?.value : at;
    const { module, name: reader = '' } = program.member(next?.callee) ?? {};
    const edge = ENDS.get(index) ?? (module === 'Array' && (!reader.startsWith('take') || count === 1) ? READERS[reader] : undefined);
    return edge !== undefined && { node, messageId: 'sorted' as const, data: { edge } };
};

const collected = (program: Program, node: ESTree.Node) => {
    const { next, isCollected } = consumed(program, node);
    return isCollected && { node, messageId: 'resultPass' as const, to: Edits.rewrite(program, next?.node, { 'Array.getSuccesses(Array.map($items, $project))': 'Array.filterMap($items, $project)' }) };
};

const isBounded = (program: Program, node: ESTree.Node): boolean =>
    Nodes.acyclic(false, (held, again) => {
        const origin = program.origin(held);
        const tuple = Nodes.as(Nodes.mutable(program.annotation(held)), 'TSTupleType');
        return Nodes.as(origin, 'ArrayExpression')?.elements.every((item) => item?.type !== 'SpreadElement' || again(item.argument)) === true || tuple?.elementTypes.every((part) => (part.type === 'TSNamedTupleMember' ? part.elementType : part).type !== 'TSRestType') === true || again(Nodes.receiver(origin, 'map'));
    })(node);

// --- [COMPOSITION] ---------------------------------------------------------------------

const passes = defineRules(import.meta.url, {
    'no-growing-array-in-reduce': {
        type: 'problem',
        description: 'Report copying the same growing array on successive reducer steps',
        messages: { growing: 'Extending this array copies all earlier entries. Keep a `Chunk` during the reduction and convert after it', concat: 'Reducing by array concatenation copies all earlier batches at each step. Flatten the batches once' },
        uses: { Array: ['reduce', 'reduceRight'], Effect: ['reduce'], Iterable: ['reduce'] },
        member: (member, program) => {
            const given = Nodes.call(member)?.arguments ?? [];
            return growths(program, given.at(-1), given.at(-2), false).map((node) => ({ node, messageId: 'growing' }));
        },
        methods: ['reduce', 'reduceRight'],
        call: ({ callee, arguments: [callback, seed] }, program) => program.isArray(callee.object) && growths(program, callback, seed, true).map((node) => ({ node, messageId: 'growing' })),
        check: { Program: (_, program) => [...new Set(program.members({ Array: ['makeReducerConcat', 'getReadonlyReducerConcat'] }).flatMap((callee) => batches(program, Nodes.call(callee) ?? callee)))].map((node) => ({ node, messageId: 'concat' })) },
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
        uses: { Array: ['map', 'sort', 'sortBy', 'sortWith'] },
        member: (member, program) => {
            const node = program.applied(member)?.node ?? member;
            return program.is(member, { Array: ['map'] }) ? collected(program, node) : sorted(program, node);
        },
        methods: ['map', 'max', 'min', 'toSorted'],
        call: (node, program) => {
            const { callee, arguments: given } = node;
            const name = Nodes.key(callee) ?? '';
            const isPlain = !node.optional && !callee.optional;
            const isExtreme = isPlain && program.isGlobal(callee.object, 'Math') && given.some((argument) => argument.type === 'SpreadElement' && !isBounded(program, argument.argument));
            const read = { map: collected, toSorted: sorted }[name];
            return [isExtreme && { node, messageId: 'extreme', data: { name } }, read !== undefined && isPlain && program.isArray(callee.object) && read(program, node)];
        },
    },
    'no-rebuilt-record': {
        type: 'suggestion',
        description: 'Report a record taken apart into entries only to replace each value under its own key',
        messages: { rebuilt: { fix: 'Every key returns unchanged. Replace the values with `Record.map`, whose callback takes the value and its key' } },
        templates: ['Record.fromEntries(Record.toEntries($record).map($entry))', 'Record.fromEntries(Array.map(Record.toEntries($record), $entry))', 'globalThis.Object.fromEntries(globalThis.Object.entries($record).map($entry))'].map((from) => ({
            messageId: 'rebuilt',
            from: from.replace('$entry', '([$key, $value]) => [$key, $mapped]'),
        })),
        rewrite: ({ $key, $mapped }, program) => program.runsEffect && $mapped !== undefined && `Record.map($record, (${program.reads($key).some((read) => Nodes.contains($mapped, read)) ? '$value, $key' : '$value'}) => $mapped)`,
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { passes };
