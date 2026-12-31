import type { ESTree } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import { Template } from '#/ast/template';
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

const finalValue = (callback: ESTree.Node | null | undefined): ESTree.Node | null | undefined => {
    const body = Node.isCallable(callback) ? callback.body : undefined;
    return body?.type === 'BlockStatement' ? Node.as(body.body.at(-1), 'ReturnStatement')?.argument : body;
};

const outcomes = (program: Program, value: ESTree.Node | null | undefined): readonly (readonly ESTree.Node[])[] => {
    const choices = Node.choices(value);
    const nestedValues = choices.flatMap((choice) => {
        const { callee, subject, rest = [] } = program.construction(choice) ?? {};
        const arms = program.is(callee, { Option: ['match'] }) ? ['onNone', 'onSome'].map((arm) => finalValue(program.property(rest[0], arm))) : [];
        const projection = program.is(callee, { Effect: ['map'] }) ? finalValue(rest[0]) : undefined;
        return [...arms, projection, program.is(callee, { Effect: ['succeed'] }) ? subject : undefined];
    });
    return choices.length === 0 ? [] : [choices, ...nestedValues.flatMap((next) => outcomes(program, next))];
};

const growths = (program: Program, callback: ESTree.Node | undefined, seed: ESTree.Node | undefined, isNative: boolean): readonly ESTree.Node[] => {
    const [accumulator] = Node.isCallable(callback) ? callback.params : [];
    const groups = outcomes(program, finalValue(callback));
    const whole = accumulator?.type === 'Identifier' ? program.variable(accumulator) : undefined;
    const records = groups.flatMap((group) => (group.length === 1 && group[0]?.type === 'ObjectExpression' ? [group[0]] : []));
    const isWhole = (node: ESTree.Node | null | undefined): boolean => whole !== undefined && program.variable(node) === whole;

    const concatenations = groups.flatMap((group) => group.filter((value) => Node.as(value, 'CallExpression')?.arguments.length !== 0 && isWhole(Node.receiver(value, 'concat')) && seed !== undefined && program.isArray(seed) && group.every((other) => other === value || isWhole(other))));
    const copies = groups.flatMap((group) => group.flatMap((value) => (isNative || group.some((other) => other !== value && !isWhole(other)) ? [] : [{ list: value, key: undefined, record: undefined, others: group }])));
    const fields = records.flatMap((record) =>
        record.properties.flatMap((property, position) => {
            const key = Node.key(property);
            const isLast = record.properties.slice(position + 1).every((later) => later.type === 'Property' && ![undefined, key].includes(Node.key(later)));
            return property.type === 'Property' && key !== undefined && isLast ? [{ list: property.value, key, record, others: [] }] : [];
        }),
    );
    const spreads = [...copies, ...fields].flatMap(({ list, key, record, others }) => {
        const elements = Node.as(list, 'ArrayExpression')?.elements ?? [];
        const binding = Node.as(accumulator, 'ObjectPattern')?.properties.find((property) => property.type === 'Property' && key !== undefined && Node.key(property) === key);
        const variable = whole ?? program.variable(Node.as(binding, 'Property')?.value);
        const isOnly = (source: ESTree.Node): boolean =>
            variable?.references.every((reference) => {
                const { member, name } = whole === undefined || key === undefined ? { member: undefined, name: '' } : Node.access(reference.identifier);
                const use = member ?? reference.identifier;
                const property = Node.owner(use, 'Property', 'value');
                const isForwarded = key !== undefined && Node.key(property) === key && records.some((other) => other === property?.parent);
                const isCopied = whole !== undefined && record !== undefined && Node.owner(use, 'SpreadElement', 'argument')?.parent === record;
                return reference.init || (!reference.isWrite() && (use === source || others.some((other) => other === use) || (member !== undefined && name !== '' && name !== key) || isCopied || isForwarded));
            }) === true;
        return elements.length < 2 || elements.includes(null)
            ? []
            : elements
                  .filter((element) => element?.type === 'SpreadElement')
                  .filter(({ argument }) => {
                      const source = Node.unwrap(argument);
                      const isField = source.type === 'MemberExpression' && !source.optional && Node.key(source) === key && isWhole(source.object);
                      return (key === undefined || whole === undefined ? variable !== undefined && program.variable(source) === variable : isField) && isOnly(source);
                  });
    });
    return [...concatenations, ...spreads];
};

const batches = (program: Program, value: ESTree.Node): readonly ESTree.CallExpression[] => {
    const reducer = Node.outer(value);
    const { name, call } = Node.access(reducer);
    const items = name === 'combineAll' ? Node.sole(call?.arguments) : undefined;
    const elements = program.literal(items, 'ArrayExpression')?.elements;
    const isOne = elements !== undefined && elements.length < 2 && elements[0]?.type !== 'SpreadElement';
    const property = Node.owner(reducer, 'Property', 'value');
    const fields = Node.owner(property, 'ObjectExpression', 'properties');
    const struct = Node.argument(reducer, 0);
    const wrappers = [fields !== undefined && program.property(fields, Node.key(property) ?? '') === reducer && fields, program.is(struct?.callee, { Struct: ['makeReducer'] }) && struct].flatMap((wrapper) => (typeof wrapper === 'object' ? [wrapper] : []));
    const next = wrappers.length === 0 ? program.reads(program.binding(reducer)).filter((read) => read.range[0] >= value.range[1]) : wrappers;
    return call !== undefined && items !== undefined && !isOne ? [call] : next.flatMap((read) => batches(program, read));
};

// --- [TRAVERSALS]

const consumer = (program: Program, node: ESTree.Node) => {
    const value = Node.outer(node);
    const result = Node.outer(program.result(value));
    const next = program.next(value) ?? (result === value ? undefined : program.next(result));
    const flow = Node.owner(value, 'CallExpression', 'arguments');
    const nextArgument = program.is(flow?.callee, { Function: ['flow'] }) ? flow?.arguments.find((_, position) => flow.arguments[position - 1] === value) : undefined;
    return { result, next, isCollected: program.is(next?.callee ?? nextArgument, { Array: ['getSuccesses'] }) };
};

const checkSort = (program: Program, node: ESTree.Node) => {
    const { result, next } = consumer(program, node);
    const { member, name, call } = Node.access(result);
    const count = program.value(next?.rest[0])?.value;
    const position = name === 'at' ? program.value(call?.arguments[0])?.value : undefined;
    const index = member?.computed === true ? program.value(member.property)?.value : position;
    const { module, name: reader = '' } = program.member(next?.callee) ?? {};
    const edge = ENDS.get(index) ?? (module === 'Array' && (!reader.startsWith('take') || count === 1) ? READERS[reader] : undefined);
    return edge !== undefined && { node, messageId: 'sorted' as const, data: { edge } };
};

const checkMap = (program: Program, node: ESTree.Node) => {
    const { next, isCollected } = consumer(program, node);
    return isCollected && { node, messageId: 'resultPass' as const, to: Template.rewrite(program, next?.node, { 'Array.getSuccesses(Array.map($items, $project))': 'Array.filterMap($items, $project)' }) };
};

const isBounded = (program: Program, node: ESTree.Node): boolean =>
    Node.acyclic(false, (items, again) => {
        const bounded = Node.match<boolean>(program.origin(items), {
            ArrayExpression: ({ elements }) => elements.every((item) => item?.type !== 'SpreadElement' || again(item.argument)),
            CallExpression: (call) => {
                const factory = program.callable(call.callee);
                const result = factory?.async === false && !factory.generator ? (factory.returnType?.typeAnnotation ?? Node.returnValue(factory)) : undefined;
                return again(program.is(call.callee, { Schema: ['Tuple'] }) ? call.arguments[0] : (Node.receiver(call, 'map') ?? result));
            },
            TSParenthesizedType: ({ typeAnnotation }) => again(typeAnnotation),
            TSTypeOperator: (type) => again(Node.withoutReadonly(type)),
            TSTypeReference: ({ typeName }) => again(Node.as(program.definition(typeName)?.node, 'TSTypeAliasDeclaration')?.typeAnnotation),
            TSTupleType: ({ elementTypes }) => elementTypes.every((part) => (part.type === 'TSNamedTupleMember' ? part.elementType : part).type !== 'TSRestType'),
            TSTypeQuery: ({ exprName }) => exprName.type === 'TSQualifiedName' && exprName.right.name === 'Type' && again(exprName.left),
        });
        return bounded === true || again(program.annotation(items));
    })(node);

// --- [COMPOSITION] ---------------------------------------------------------------------

const passes = defineRules(import.meta.url, {
    'no-growing-array-in-reduce': {
        type: 'problem',
        description: 'Report copying the same growing array on successive reducer steps',
        messages: { growing: 'Extending this array copies all earlier entries. Keep a `Chunk` during the reduction and convert after it', concat: 'Reducing by array concatenation copies all earlier batches at each step. Flatten the batches once' },
        uses: { Array: ['reduce', 'reduceRight'], Effect: ['reduce'], Iterable: ['reduce'] },
        member: (member, program) => {
            const inputs = Node.call(member)?.arguments ?? [];
            return growths(program, inputs.at(-1), inputs.at(-2), false).map((node) => ({ node, messageId: 'growing' }));
        },
        methods: ['reduce', 'reduceRight'],
        call: ({ callee, arguments: [callback, seed] }, program) => program.isArray(callee.object) && growths(program, callback, seed, true).map((node) => ({ node, messageId: 'growing' })),
        program: (program) => [...new Set(program.members({ Array: ['makeReducerConcat', 'getReadonlyReducerConcat'] }).flatMap((callee) => batches(program, Node.call(callee) ?? callee)))].map((node) => ({ node, messageId: 'concat' })),
    },
    'no-two-pass-array': {
        type: 'problem',
        description: 'Report a temporary array or copied sort that can be avoided by a single traversal',
        messages: {
            sorted: 'A copied sort only reads its {{edge}} element. Select the extreme in one pass, keeping the {{edge}} item on ties and preserving the empty result',
            flatten: 'This callback returns each item unchanged. Use `flat()` to flatten the array one level',
            unboxed: { fix: 'The `Option` turns into a `Result` only to be dropped. Collect the projection with `Array.getSomes`' },
            resultPass: { fix: 'Use `Array.filterMap` to map and collect successful results in one traversal' },
            extreme: 'Spreading a growing iterable into `Math.{{name}}` can exceed the call argument limit. Fold it with the corresponding numeric reducer',
        },
        templates: [{ messageId: 'unboxed', from: 'Array.filterMap($items, ($item) => Result.fromOption($option, Function.constVoid))', to: 'Array.getSomes(Array.map($items, ($item) => $option))' }],
        uses: { Array: ['map', 'sort', 'sortBy', 'sortWith'] },
        member: (member, program) => {
            const node = program.application(member)?.node ?? member;
            return program.is(member, { Array: ['map'] }) ? checkMap(program, node) : checkSort(program, node);
        },
        methods: ['flatMap', 'map', 'max', 'min', 'toSorted'],
        call: (node, program) => {
            const { callee, arguments: inputs } = node;
            const name = program.key(callee) ?? '';
            const isPlain = !node.optional && !callee.optional;
            const read = {
                map: checkMap,
                toSorted: checkSort,
                flatMap: () => {
                    const callback = Node.as(Node.sole(inputs), 'ArrowFunctionExpression');
                    const parameter = Node.as(Node.sole(callback?.params), 'Identifier');
                    return callback?.async === false && parameter !== undefined && Node.as(Node.returnValue(callback), 'Identifier')?.name === parameter.name && { node, messageId: 'flatten' as const };
                },
            }[name];
            const isExtreme = read === undefined && isPlain && program.isGlobal(callee.object, 'Math') && inputs.some((argument) => argument.type === 'SpreadElement' && !isBounded(program, argument.argument));
            return [isExtreme ? { node, messageId: 'extreme', data: { name } } : undefined, read !== undefined && isPlain && program.isArray(callee.object) ? read(program, node) : undefined];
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
        rewrite: ({ $key, $mapped }, program) => program.effects.used && $mapped !== undefined && `Record.map($record, (${program.reads($key).some((read) => Node.contains($mapped, read)) ? '$value, $key' : '$value'}) => $mapped)`,
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { passes };
