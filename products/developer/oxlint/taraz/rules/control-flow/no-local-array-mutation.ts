import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MUTATORS = new Set(['copyWithin', 'fill', 'pop', 'push', 'reverse', 'shift', 'sort', 'splice', 'unshift']);
const COPIES = new Set(['concat', 'filter', 'flat', 'flatMap', 'map', 'slice', 'toReversed', 'toSorted', 'toSpliced']);
const EFFECT_ARRAY = { Array: ['filter', 'filterMap', 'fromIterable', 'make', 'makeBy', 'map', 'range', 'sort', 'sortBy', 'sortWith'] };
const isArrayType = Nodes.is('TSArrayType', 'TSTupleType');

// --- [OPERATIONS] ----------------------------------------------------------------------

const builtHere = (sourceCode: SourceCode, value: ESTree.Node, typed = false): boolean => {
    const subject = Nodes.unwrap(value);
    const held = Scopes.origin(sourceCode, subject);
    const initial = held === subject || (held !== undefined && held.range[1] <= subject.range[0]) ? held : undefined;
    const made = initial?.type === 'AwaitExpression' ? initial.argument : initial;
    const awaited = made !== initial;
    const callee = made?.type === 'CallExpression' || made?.type === 'NewExpression' ? made.callee : undefined;
    const method = Nodes.key(callee);
    const annotation = typed ? Scopes.definition(Scopes.resolve(sourceCode, value))?.name.typeAnnotation?.typeAnnotation : undefined;
    const named = annotation?.type === 'TSTypeReference' && annotation.typeName.type === 'Identifier' ? annotation.typeName.name : undefined;
    return (
        (!awaited && made?.type === 'ArrayExpression') ||
        (callee !== undefined && !awaited && Scopes.isGlobal(sourceCode, callee, 'Array')) ||
        (callee?.type === 'MemberExpression' && ((Scopes.isGlobal(sourceCode, callee.object, 'Array') && (awaited ? method === 'fromAsync' : method === 'from' || method === 'of')) || (!awaited && method !== undefined && COPIES.has(method) && builtHere(sourceCode, callee.object, true)))) ||
        (!awaited && Members.is(sourceCode, callee, EFFECT_ARRAY)) ||
        isArrayType(annotation?.type === 'TSTypeOperator' && annotation.operator === 'readonly' ? annotation.typeAnnotation : annotation) ||
        ((named === 'Array' || named === 'ReadonlyArray') && !Scopes.binds(sourceCode.getScope(value), named))
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noLocalArrayMutation = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report in-place mutation of a locally built array',
    messages: {
        mutation: '`.{{method}}()` mutates a local array in place, build the array with `Array` transforms, `toSorted`/`toReversed`/`toSpliced`, or a fold',
    },
    check: {
        CallExpression: (node, { sourceCode }) => {
            const { callee } = node;
            const method = Nodes.key(callee);
            const receiver = method !== undefined && MUTATORS.has(method) && callee.type === 'MemberExpression' ? Nodes.unwrap(callee.object) : undefined;
            return method !== undefined && receiver?.type === 'Identifier' && builtHere(sourceCode, receiver) ? [{ node, messageId: 'mutation', data: { method } }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noLocalArrayMutation };
