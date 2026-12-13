import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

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
    const binding = parent?.type === 'VariableDeclarator' && parent.id.type === 'Identifier' && parent.init === value && parent.parent.type === 'VariableDeclaration' && parent.parent.kind === 'const' ? sourceCode.getDeclaredVariables(parent)[0] : undefined;
    const next = wrapper === undefined ? Scopes.reads(binding).filter((read) => read.range[0] >= value.range[1]) : [wrapper];
    return bulk?.arguments.length === 1 && !singleBatch ? [bulk] : next.flatMap((read) => bulkReads(sourceCode, read));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noGrowingArrayInReduce = Rule.make(import.meta.url, {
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
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noGrowingArrayInReduce };
