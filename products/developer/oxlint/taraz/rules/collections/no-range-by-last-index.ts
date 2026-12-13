import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRangeByLastIndex = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report deriving a possibly empty interval with the non-empty `Array.range`',
    messages: {
        range: '`Array.range` includes its first element even when the last index precedes it. Iterate the source array keys or construct an array from the interval length',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Array: ['range'] }).flatMap((member) => {
                const call = Nodes.call(member);
                const [first, last, extra] = call?.arguments ?? [];
                const end = last === undefined ? undefined : Nodes.unwrap(last);
                const start = Scopes.value(sourceCode, first)?.value;
                const interval = call !== undefined && !call.optional && extra === undefined && typeof start === 'number' && Number.isSafeInteger(start) && end?.type === 'BinaryExpression' && end.operator === '-' && Scopes.value(sourceCode, end.right)?.value === 1;
                const exclusive = interval ? Scopes.value(sourceCode, end.left)?.value : undefined;
                const object = interval && end.left.type === 'MemberExpression' && Nodes.key(end.left) === 'length' ? end.left.object : undefined;
                const array = Scopes.origin(sourceCode, object, 'unescaped');
                const target = object?.type === 'Identifier' ? Scopes.resolve(sourceCode, object) : undefined;
                const written = Scopes.definition(target)?.name.typeAnnotation?.typeAnnotation;
                const tuple = written?.type === 'TSTypeOperator' && written.operator === 'readonly' ? written.typeAnnotation : written;
                const fixed = array?.type === 'ArrayExpression' ? array.elements.filter((item) => item?.type !== 'SpreadElement').length : undefined;
                const required = tuple?.type === 'TSTupleType' ? tuple.elementTypes.filter((part) => part.type !== 'TSRestType' && part.type !== 'TSOptionalType' && (part.type !== 'TSNamedTupleMember' || !part.optional)).length : undefined;
                const branch = call?.parent.type === 'ConditionalExpression' ? call.parent : undefined;
                const condition = branch?.consequent === call && branch?.test.type === 'BinaryExpression' ? branch.test : undefined;
                const comparison = condition?.left;
                const checked = object !== undefined && comparison?.type === 'MemberExpression' && Nodes.key(comparison) === 'length' && target !== undefined && Scopes.resolve(sourceCode, comparison.object) === target && Scopes.array(sourceCode, object);
                const threshold = checked ? Scopes.value(sourceCode, condition?.right)?.value : undefined;
                const guarded = typeof start === 'number' && typeof threshold === 'number' && ((condition?.operator === '>' && threshold >= start) || (condition?.operator === '>=' && threshold > start));
                const nonEmpty = interval && (guarded || [exclusive, fixed, required].some((bound) => typeof bound === 'number' && bound > start));
                return interval && !nonEmpty ? [{ node: call, messageId: 'range' }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRangeByLastIndex };
