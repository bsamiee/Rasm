import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Components } from '#/ast/components';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIFECYCLE = ['parts', 'update', 'view'];
const INTL = new Set(['Intl', 'globalThis']);
const FORMATTERS = new Set(Object.getOwnPropertyNames(Intl).filter((name) => /^[A-Z]/u.test(name) && name !== Intl.Locale.name));
const CALLABLE = new Set([Intl.Collator.name, Intl.DateTimeFormat.name, Intl.NumberFormat.name]);
const ARRAY_METHODS = ['filter', 'flatMap', 'forEach', 'map', 'sort', 'toSorted'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const renders = (sourceCode: SourceCode, node: ESTree.Node, render: ESTree.Node, seen = new Set<ESTree.Node>()): boolean => {
    const owner = Nodes.closest(node, Nodes.isCallable);
    const call = owner?.parent?.type === 'CallExpression' ? owner.parent : undefined;
    const memo = call?.arguments[0] === owner && Members.is(sourceCode, call?.callee, { Function: ['memoize', 'memoizeIdempotent'] }) ? call : undefined;
    const invoked = memo !== undefined && Nodes.contains(render, memo) ? memo : owner;
    const declaration = invoked?.type === 'FunctionDeclaration' ? invoked : invoked?.parent;
    const method = call?.callee;
    const name = Nodes.key(method);
    const receiver = method?.type === 'MemberExpression' ? method.object : undefined;
    const origin = Scopes.origin(sourceCode, receiver);
    const key = call?.arguments[0];
    const freshKey = Nodes.isCallable(key) || key?.type === 'ObjectExpression' || key?.type === 'ArrayExpression';
    const cache =
        name === 'getOrInsertComputed' &&
        call?.arguments[1] === owner &&
        origin?.type === 'NewExpression' &&
        (Scopes.isGlobal(sourceCode, origin.callee, 'Map') || Scopes.isGlobal(sourceCode, origin.callee, 'WeakMap')) &&
        (freshKey || (origin.arguments.length === 0 && Nodes.contains(render, origin) && Scopes.reads(receiver === undefined ? undefined : Scopes.resolve(sourceCode, receiver)).length <= 1));
    const array = (key === owner && origin?.type === 'ArrayExpression' && ARRAY_METHODS.includes(name ?? '')) || (call?.arguments[1] === owner && Members.is(sourceCode, method, { Array: ARRAY_METHODS }));
    return (
        owner === render ||
        (owner !== undefined &&
            !seen.has(owner) &&
            [Nodes.call(invoked), ...(declaration?.type === 'VariableDeclarator' || declaration?.type === 'FunctionDeclaration' ? sourceCode.getDeclaredVariables(declaration).flatMap((binding) => Scopes.reads(binding).map(Nodes.call)) : []), cache || array ? call : undefined].some(
                (site) => site !== undefined && renders(sourceCode, site, render, new Set([...seen, owner])),
            ))
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRenderIntlAllocation = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report an Intl formatter constructed during render',
    messages: {
        allocated: '`{{name}}` constructs an Intl formatter inside `{{callback}}`, reuse a formatter or cache it outside this callback',
    },
    check: {
        Program: (_, { sourceCode }) => {
            const callbacks = Components.callbacks(sourceCode, LIFECYCLE);
            return (callbacks.length === 0 ? [] : Scopes.globals(sourceCode, INTL)).flatMap((global) => {
                const { parent } = global;
                const qualified = parent?.type === 'MemberExpression' && parent.object === global && Nodes.key(parent) === 'Intl' ? parent : undefined;
                const intl = global.type === 'Identifier' && global.name === 'globalThis' ? qualified : global;
                const member = intl?.parent;
                const name = member?.type === 'MemberExpression' && member.object === intl ? Nodes.key(member) : undefined;
                const allocated = member?.parent;
                const constructs = name !== undefined && FORMATTERS.has(name) && (allocated?.type === 'NewExpression' || (allocated?.type === 'CallExpression' && CALLABLE.has(name))) && allocated.callee === member;
                return constructs ? callbacks.filter(({ value }) => renders(sourceCode, allocated, Nodes.unwrap(value))).map(({ callback }) => ({ node: allocated, messageId: 'allocated', data: { name: sourceCode.getText(allocated.callee), callback } })) : [];
            });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRenderIntlAllocation };
