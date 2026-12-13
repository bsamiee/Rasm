import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const returnedBy = (value: ESTree.Node, parent = value.parent): ESTree.ArrowFunctionExpression | ESTree.Function | undefined =>
    Nodes.isCallable(parent) && parent.body === value
        ? parent
        : parent?.type === 'ReturnStatement' && parent.argument === value && parent.parent.type === 'BlockStatement' && parent.parent.body.at(-1) === parent && Nodes.isCallable(parent.parent.parent)
          ? parent.parent.parent
          : (parent?.type === 'TSAsExpression' || parent?.type === 'TSNonNullExpression' || parent?.type === 'TSSatisfiesExpression') && parent.expression === value
            ? returnedBy(parent)
            : undefined;

const reduction = (sourceCode: SourceCode, value: ESTree.Node): ReturnType<typeof returnedBy> => {
    const { parent } = value;
    const callback = returnedBy(value);
    const owner = callback?.parent;
    return owner?.type === 'CallExpression' && owner.arguments.at(-1) === callback
        ? Members.is(sourceCode, owner.callee, { Array: ['reduce', 'reduceRight'], Effect: ['reduce'], Iterable: ['reduce'] })
            ? callback
            : Members.is(sourceCode, owner.callee, { Effect: ['map'] })
              ? reduction(sourceCode, owner)
              : undefined
        : owner?.type === 'Property' && owner.value === callback && (Nodes.key(owner) === 'onSome' || Nodes.key(owner) === 'onNone') && owner.parent.type === 'ObjectExpression' && owner.parent.parent.type === 'CallExpression' && Members.is(sourceCode, owner.parent.parent.callee, { Option: ['match'] })
          ? reduction(sourceCode, owner.parent.parent)
          : parent?.type === 'CallExpression' && parent.arguments[0] === value && Members.is(sourceCode, parent.callee, { Effect: ['succeed'] })
            ? reduction(sourceCode, parent)
            : undefined;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noGrowingArrayInReduce = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report copying the same accumulated array on successive reducer steps',
    messages: { growing: 'Appending to this accumulated array copies all earlier entries. Append to a `Chunk` and convert after the reduction' },
    check: {
        SpreadElement: (node, { sourceCode }) => {
            const { parent: array } = node;
            const property = array.type === 'ArrayExpression' && array.elements.some((element) => element !== null && element.type !== 'SpreadElement') ? array.parent : undefined;
            const key = Nodes.key(property);
            const record = property?.type === 'Property' && key !== undefined && property.value === array && property.parent.type === 'ObjectExpression' ? property.parent : undefined;
            const [acc] =
                record !== undefined && property?.type === 'Property' && record.properties.slice(record.properties.indexOf(property) + 1).every((held) => held.type === 'Property' && Nodes.key(held) !== undefined && Nodes.key(held) !== key)
                    ? (reduction(sourceCode, record)?.params ?? [])
                    : [];
            const source = Nodes.unwrap(node.argument);
            const base = source.type === 'MemberExpression' && !source.optional ? source.object : source;
            const variable = acc === undefined || base.type !== 'Identifier' ? undefined : Scopes.resolve(sourceCode, base);
            const definition = Scopes.definition(variable);
            const direct = acc?.type === 'Identifier' && source.type === 'MemberExpression' && Nodes.key(source) === key && definition?.name === acc;
            const unpacked =
                acc?.type === 'ObjectPattern' &&
                source.type === 'Identifier' &&
                definition !== undefined &&
                acc.properties.some((held) => held.type === 'Property' && Nodes.key(held) === key && held.value === definition.name);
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
