import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const returnedBy = (value: ESTree.Node): ESTree.ArrowFunctionExpression | ESTree.Function | undefined => {
    const { parent } = value;
    const direct = Nodes.isCallable(parent) && parent.body === value ? parent : undefined;
    const block = parent?.type === 'ReturnStatement' && parent.argument === value && parent.parent.type === 'BlockStatement' && parent.parent.body.at(-1) === parent ? parent.parent.parent : undefined;
    const wrapped = (parent?.type === 'TSAsExpression' || parent?.type === 'TSNonNullExpression' || parent?.type === 'TSSatisfiesExpression') && parent.expression === value ? parent : undefined;
    return direct ?? (Nodes.isCallable(block) ? block : undefined) ?? (wrapped === undefined ? undefined : returnedBy(wrapped));
};

const reduction = (sourceCode: SourceCode, value: ESTree.Node): ReturnType<typeof returnedBy> => {
    const { parent } = value;
    const callback = returnedBy(value);
    const owner = callback?.parent;
    const call = owner?.type === 'CallExpression' && owner.arguments.at(-1) === callback ? owner : undefined;
    const branch =
        owner?.type === 'Property' && owner.value === callback && (Nodes.key(owner) === 'onSome' || Nodes.key(owner) === 'onNone') && owner.parent.type === 'ObjectExpression' && owner.parent.parent.type === 'CallExpression' && Members.is(sourceCode, owner.parent.parent.callee, { Option: ['match'] })
            ? owner.parent.parent
            : undefined;
    const mapped = call !== undefined && Members.is(sourceCode, call.callee, { Effect: ['map'] }) ? call : undefined;
    const succeeded = parent?.type === 'CallExpression' && parent.arguments[0] === value && Members.is(sourceCode, parent.callee, { Effect: ['succeed'] }) ? parent : undefined;
    const wrapper = branch ?? mapped ?? succeeded;
    return (Members.is(sourceCode, call?.callee, { Array: ['reduce', 'reduceRight'], Effect: ['reduce'], Iterable: ['reduce'] }) ? callback : undefined) ?? (wrapper === undefined ? undefined : reduction(sourceCode, wrapper));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noGrowingArrayInReduce = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report copying the same accumulated array on successive reducer steps',
    messages: { growing: 'Appending to this accumulated array copies all earlier entries. Append to a `Chunk` and convert after the reduction' },
    check: {
        SpreadElement: (node, { sourceCode }) => {
            const { parent } = node;
            const property = parent.type === 'ArrayExpression' && parent.elements.some((element) => element !== null && element.type !== 'SpreadElement') ? parent.parent : undefined;
            const key = Nodes.key(property);
            const record = property?.type === 'Property' && key !== undefined && property.value === parent && property.parent.type === 'ObjectExpression' ? property.parent : undefined;
            const [acc] = record !== undefined && property !== undefined && record.properties.every((held) => held.range[0] <= property.range[0] || (held.type === 'Property' && Nodes.key(held) !== undefined && Nodes.key(held) !== key)) ? (reduction(sourceCode, record)?.params ?? []) : [];
            const source = Nodes.unwrap(node.argument);
            const base = source.type === 'MemberExpression' && !source.optional ? source.object : source;
            const variable = acc === undefined || base.type !== 'Identifier' ? undefined : Scopes.resolve(sourceCode, base);
            const definition = Scopes.definition(variable);
            const direct = acc?.type === 'Identifier' && source.type === 'MemberExpression' && Nodes.key(source) === key && definition?.name === acc;
            const unpacked = acc?.type === 'ObjectPattern' && source.type === 'Identifier' && definition !== undefined && acc.properties.some((held) => held.type === 'Property' && Nodes.key(held) === key && held.value === definition.name);
            return (direct || unpacked) &&
                variable?.references.every((reference) => {
                    const { identifier, init } = reference;
                    const use = direct && identifier.parent.type === 'MemberExpression' && identifier.parent.object === identifier ? identifier.parent : identifier;
                    return init || (!reference.isWrite() && (use === source || (use !== identifier && Nodes.key(use) !== key) || use.parent.type === 'SpreadElement' || (use.parent.type === 'Property' && use.parent.value === use)));
                }) === true
                ? [{ node, messageId: 'growing' }]
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noGrowingArrayInReduce };
