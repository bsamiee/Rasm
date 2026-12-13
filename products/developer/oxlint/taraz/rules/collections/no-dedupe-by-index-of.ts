import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EQUALITY = new Set(['==', '===']);
const IDENTITY = new Set(['indexOf', 'lastIndexOf']);
const SEARCH = new Set(['findIndex', 'findLastIndex']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noDedupeByIndexOf = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report deduplication by searching the list for each element',
    messages: {
        scan: '`filter` searches the same array for each element. Index stable keys once, preserving equality and which occurrence survives',
    },
    check: {
        CallExpression: ({ callee, arguments: [callback], optional }, { sourceCode }) => {
            const filter = callee.type === 'MemberExpression' && !callee.optional && !optional && Nodes.key(callee) === 'filter' && Nodes.isCallable(callback) ? callee : undefined;
            const test = filter === undefined ? undefined : Nodes.returned(callback);
            const [left, right] = test?.type === 'BinaryExpression' && EQUALITY.has(test.operator) ? [test.left, test.right] : [];
            const search = (left?.type === 'CallExpression' ? left : undefined) ?? (right?.type === 'CallExpression' ? right : undefined);
            const position = search === left ? right : left;
            const method = search?.callee.type === 'MemberExpression' && !search.optional && !search.callee.optional && search.arguments.length === 1 ? search.callee : undefined;
            const member = Nodes.key(method) ?? '';
            const [item, index, array] = method !== undefined && Nodes.isCallable(callback) ? callback.params : [];
            const receiver = method !== undefined && (IDENTITY.has(member) || SEARCH.has(member)) && position !== undefined && Scopes.reads(Scopes.declared(sourceCode, index)).includes(position) ? Scopes.resolve(sourceCode, method.object) : undefined;
            const sameArray = method !== undefined && filter !== undefined && receiver !== undefined && (receiver === Scopes.resolve(sourceCode, filter.object) || Scopes.reads(Scopes.declared(sourceCode, array)).includes(method.object)) && Scopes.array(sourceCode, filter.object);
            const [argument] = sameArray ? (search?.arguments ?? []) : [];
            const matched = SEARCH.has(member) && Nodes.isCallable(argument) ? Nodes.returned(argument) : undefined;
            const readsItem = Scopes.reads(Scopes.declared(sourceCode, item));
            const readsCandidate = Nodes.isCallable(argument) ? Scopes.reads(Scopes.declared(sourceCode, argument.params[0])) : [];
            const equivalent =
                matched?.type === 'BinaryExpression' &&
                matched.operator === '===' &&
                [
                    [matched.left, matched.right],
                    [matched.right, matched.left],
                ].some(
                    ([candidate, held]) =>
                        candidate !== undefined &&
                        held !== undefined &&
                        ((readsCandidate.includes(candidate) && readsItem.includes(held)) ||
                            (candidate.type === 'MemberExpression' && held.type === 'MemberExpression' && !candidate.optional && !held.optional && Nodes.key(candidate) !== undefined && Nodes.key(candidate) === Nodes.key(held) && readsCandidate.includes(candidate.object) && readsItem.includes(held.object))),
                );
            return (IDENTITY.has(member) && argument !== undefined && readsItem.includes(argument)) || equivalent ? [{ node: callee, messageId: 'scan' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noDedupeByIndexOf };
