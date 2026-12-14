import type { ESTree, Fixer, SourceCode } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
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

const returnedBy = (value: ESTree.Node): ESTree.ArrowFunctionExpression | ESTree.Function | undefined => {
    const { parent } = value;
    const direct = Nodes.isCallable(parent) && parent.body === value ? parent : undefined;
    const block = parent?.type === 'ReturnStatement' && parent.argument === value && parent.parent.type === 'BlockStatement' && parent.parent.body.at(-1) === parent ? parent.parent.parent : undefined;
    const wrapped = (parent?.type === 'TSAsExpression' || parent?.type === 'TSNonNullExpression' || parent?.type === 'TSSatisfiesExpression') && parent.expression === value ? parent : undefined;
    const choice = parent?.type === 'ConditionalExpression' && parent.test !== value ? parent : undefined;
    const outer = wrapped ?? choice;
    return direct ?? (Nodes.isCallable(block) ? block : undefined) ?? (outer === undefined ? undefined : returnedBy(outer));
};

const alternatives = (value: ESTree.Node): readonly ESTree.Node[] => {
    const { parent } = value;
    const choice = parent?.type === 'ConditionalExpression' && parent.test !== value ? parent : undefined;
    const sibling = choice?.consequent === value ? choice.alternate : choice?.consequent;
    const wrapper = parent !== null && Nodes.unwrap(parent) === Nodes.unwrap(value) ? parent : undefined;
    const outer = choice ?? wrapper;
    return [...(sibling === undefined ? [] : [Nodes.unwrap(sibling)]), ...(outer === undefined ? [] : alternatives(outer))];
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
    const native = owner?.type === 'CallExpression' && owner.arguments[0] === callback && owner.callee.type === 'MemberExpression' && (Nodes.key(owner.callee) === 'reduce' || Nodes.key(owner.callee) === 'reduceRight') && Scopes.array(sourceCode, owner.callee.object);
    return (native || Members.is(sourceCode, call?.callee, { Array: ['reduce', 'reduceRight'], Effect: ['reduce'], Iterable: ['reduce'] }) ? callback : undefined) ?? (wrapper === undefined ? undefined : reduction(sourceCode, Pipes.result(sourceCode, wrapper)));
};

const bulkReads = (sourceCode: SourceCode, value: ESTree.Node): readonly ESTree.CallExpression[] => {
    const { parent } = value;
    const bulk = parent?.type === 'MemberExpression' && parent.object === value && Nodes.key(parent) === 'combineAll' ? Nodes.call(parent) : undefined;
    const key = Nodes.key(parent);
    const fields = parent?.type === 'Property' && parent.value === value && key !== undefined && parent.parent.type === 'ObjectExpression' && Scopes.property(sourceCode, parent.parent, key) === value ? parent.parent : undefined;
    const struct = parent?.type === 'CallExpression' && parent.arguments[0] === value && Members.is(sourceCode, parent.callee, { Struct: ['makeReducer'] }) ? parent : undefined;
    const cast = parent !== null && Nodes.unwrap(parent) === Nodes.unwrap(value) ? parent : undefined;
    const wrapper = fields ?? struct ?? cast;
    const input = Scopes.origin(sourceCode, bulk?.arguments[0], 'unescaped');
    const singleBatch = input?.type === 'ArrayExpression' && input.elements.length < 2 && input.elements[0]?.type !== 'SpreadElement';
    const next = wrapper === undefined ? Scopes.reads(Scopes.bound(sourceCode, value)).filter((read) => read.range[0] >= value.range[1]) : [wrapper];
    return bulk?.arguments.length === 1 && !singleBatch ? [bulk] : next.flatMap((read) => bulkReads(sourceCode, read));
};
const wrappedValue = (node: ESTree.Node): ESTree.Node => {
    const { parent } = node;
    return parent !== null && Nodes.unwrap(parent) === Nodes.unwrap(node) ? wrappedValue(parent) : node;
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

const passes = Rule.family(import.meta.url, {
    'no-growing-array-in-reduce': {
        type: 'problem',
        description: 'Report copying the same growing array on successive reducer steps',
        messages: {
            growing: 'Extending this array copies all earlier entries. Keep a `Chunk` during the reduction and convert after it',
            concat: 'Reducing by array concatenation copies all earlier batches at each step. Flatten the batches once',
        },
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
                const returned = record ?? expanding;
                const choices = returned === undefined ? [] : alternatives(returned);
                const retains = choices.every((alternate) => whole && Scopes.resolve(sourceCode, alternate) === variable);
                return retains &&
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
            eager: { suggest: 'Adjacent filter and map passes allocate an intermediate array. Use an iterator or a single flatMap where callback order permits' },
            sorted: 'A copied sort only reads its {{edge}} element. Select the extreme in one pass, keeping the {{edge}} item on ties and preserving the empty result',
            twoPass: 'Mapping to `Option` and collecting with `Array.getSomes` walks the list twice. Use `Array.filterMap` with a `Result` mapper',
            resultPass: { fix: 'Use `Array.filterMap` to map and collect successful results in one traversal' },
            iterator: { fix: 'The constructor accepts an iterable. Map the source iterator directly' },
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
                    (method === 'min' || method === 'max') &&
                    callee.type === 'MemberExpression' &&
                    node.arguments.some((arg) => arg.type === 'SpreadElement') &&
                    Scopes.isGlobal(sourceCode, callee.object, 'Math') &&
                    node.arguments.some((arg) => arg.type === 'SpreadElement' && !fixed(sourceCode, arg.argument, new Set()));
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
                    (eager ? [{ node, messageId: 'eager', to: (fixer: Fixer) => [fixer.insertTextAfter(first.object, '.values()'), fixer.insertTextAfter(node, '.toArray()')] }] : undefined) ??
                    (extreme ? [{ node, messageId: 'extreme', data: { name: method } }] : undefined) ??
                    (edge !== undefined && (sorted || (copied && native)) ? [{ node, messageId: 'sorted', data: { edge } }] : undefined) ??
                    (collect !== undefined && (mapped || (method === 'map' && native)) ? [{ node, messageId: collect === 'getSomes' ? 'twoPass' : 'resultPass', to: Edits.rewrite(sourceCode, next?.node, { 'Array.getSuccesses(Array.map($items, $project))': 'Array.filterMap($items, $project)' }) }] : [])
                );
            },
            NewExpression: ({ callee, arguments: args }, { sourceCode }) => {
                const [input] = args;
                const mapped = args.length === 1 && input !== undefined ? Nodes.unwrap(input) : undefined;
                const mapper = mapped?.type === 'CallExpression' && mapped.arguments.length === 1 ? mapped.arguments[0] : undefined;
                const entries =
                    mapped?.type === 'CallExpression' &&
                    !mapped.optional &&
                    mapped.callee.type === 'MemberExpression' &&
                    !mapped.callee.optional &&
                    Nodes.key(mapped.callee) === 'map' &&
                    mapped.callee.object.type === 'ArrayExpression' &&
                    mapped.callee.object.elements.length === 1 &&
                    mapped.callee.object.elements[0]?.type === 'SpreadElement'
                        ? mapped.callee.object
                        : undefined;
                const spread = entries?.elements[0]?.type === 'SpreadElement' ? entries.elements[0] : undefined;
                const map = spread !== undefined && Scopes.isGlobal(sourceCode, callee, 'Map');
                const selecting = spread !== undefined && mapper?.type === 'ArrowFunctionExpression' && !mapper.async && mapper.params.length <= 2 && mapper.params.every((param) => param.type === 'Identifier') && (map || Scopes.isGlobal(sourceCode, callee, 'Set'));
                const made = Scopes.origin(sourceCode, selecting ? spread.argument : undefined);
                const values = made?.type === 'NewExpression' && Scopes.isGlobal(sourceCode, made.callee, 'Set') ? made.arguments[0] : made;
                const primitives = values?.type === 'ArrayExpression' && values.elements.every((item) => item !== null && Scopes.value(sourceCode, item) !== undefined);
                const body = selecting ? Nodes.returned(mapper) : undefined;
                return selecting && mapped !== undefined && entries !== undefined && body !== undefined && (!map || Nodes.unwrap(body).type === 'ArrayExpression') && projection(sourceCode, body, new Set(mapper.params.flatMap((param) => Scopes.reads(Scopes.declared(sourceCode, param)))), primitives)
                    ? [{ node: mapped, messageId: 'iterator', to: Edits.to(sourceCode, entries, 'globalThis.Iterator.from($items)', { $items: spread.argument }) }]
                    : [];
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { passes };
