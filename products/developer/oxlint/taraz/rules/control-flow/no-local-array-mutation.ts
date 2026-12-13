import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MUTATORS = new Set(['copyWithin', 'fill', 'pop', 'push', 'reverse', 'shift', 'sort', 'splice', 'unshift']);
const REDUCE = { Array: ['reduce', 'reduceRight'] };
const NATIVE_REDUCE = new Set(['reduce', 'reduceRight']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const owned = (sourceCode: SourceCode, value: ESTree.Node): boolean => {
    const held = Scopes.origin(sourceCode, value) ?? Nodes.unwrap(value);
    const variable = Scopes.resolve(sourceCode, held);
    const definition = Scopes.definition(variable);
    const functionNode = definition?.type === 'Parameter' ? definition.node : undefined;
    const reducer = Nodes.isCallable(functionNode) && functionNode.params[0] === definition?.name && functionNode.parent.type === 'CallExpression' ? functionNode : undefined;
    const call = reducer?.parent;
    const effect = call?.type === 'CallExpression' && Members.is(sourceCode, call.callee, REDUCE) ? Pipes.applied(sourceCode, call.callee) : undefined;
    const native = call?.type === 'CallExpression' && call.arguments[0] === reducer && call.callee.type === 'MemberExpression' && NATIVE_REDUCE.has(Nodes.key(call.callee) ?? '') && Scopes.array(sourceCode, call.callee.object);
    const effectSeed = effect?.subject !== undefined && effect.rest[1] === reducer ? effect.rest[0] : undefined;
    const seed = effectSeed ?? (native ? call.arguments[1] : undefined);
    const endings =
        reducer?.body === null || reducer?.body === undefined
            ? []
            : Nodes.all(sourceCode, reducer.body, {
                  matches: (node) => node.type === 'ReturnStatement',
                  enters: (node) => !Nodes.isCallable(node) && !Nodes.isClass(node),
              });
    const keepsSeed = seed?.type === 'ArrayExpression' && variable?.references.every((reference) => !reference.isWrite()) === true && endings.length > 0 && endings.every((node) => node.type === 'ReturnStatement' && node.argument !== null && Scopes.resolve(sourceCode, node.argument) === variable);
    return Nodes.unwrap(value).type === 'Identifier' && (Scopes.array(sourceCode, value, 'fresh') || keepsSeed);
};

const indexed = (sourceCode: SourceCode, target: ESTree.Node): boolean => {
    const key = target.type === 'MemberExpression' ? Scopes.key(sourceCode, target) : undefined;
    const index = typeof key === 'string' ? Number(key) : Number.NaN;
    return target.type === 'MemberExpression' && (key === 'length' || (key === String(index) && Number.isInteger(index) && index >= 0 && index < 2 ** 32 - 1)) && owned(sourceCode, target.object);
};

const writesIndex = (sourceCode: SourceCode, target: ESTree.Node | null): boolean => {
    const node = target === null ? undefined : Nodes.unwrap(target);
    return (
        (node !== undefined && indexed(sourceCode, node)) ||
        (node?.type === 'ArrayPattern' && node.elements.some((part) => writesIndex(sourceCode, part))) ||
        (node?.type === 'ObjectPattern' && node.properties.some((part) => writesIndex(sourceCode, part))) ||
        (node?.type === 'Property' && writesIndex(sourceCode, node.value)) ||
        (node?.type === 'AssignmentPattern' && writesIndex(sourceCode, node.left)) ||
        (node?.type === 'RestElement' && writesIndex(sourceCode, node.argument))
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLocalArrayMutation = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report in-place mutation of a locally built array',
    messages: {
        mutation: '`.{{method}}()` mutates a local array in place. Build its final contents with `Array` transforms, `toSorted`/`toReversed`/`toSpliced`, or a collection builder',
        indexed: 'This write mutates a local array slot or length. Compute its final elements with a traversal',
    },
    check: {
        CallExpression: (node, { sourceCode }) => {
            const { callee } = node;
            const method = Scopes.key(sourceCode, callee);
            const receiver = method !== undefined && MUTATORS.has(method) && callee.type === 'MemberExpression' ? callee.object : undefined;
            const empty = (method === 'push' || method === 'unshift') && node.arguments.length === 0;
            return method !== undefined && receiver !== undefined && !empty && owned(sourceCode, receiver) ? [{ node, messageId: 'mutation', data: { method } }] : [];
        },
        AssignmentExpression: (node, { sourceCode }) => (writesIndex(sourceCode, node.left) ? [{ node, messageId: 'indexed' }] : []),
        UpdateExpression: (node, { sourceCode }) => (indexed(sourceCode, node.argument) ? [{ node, messageId: 'indexed' }] : []),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLocalArrayMutation };
