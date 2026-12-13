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
const MEMOIZERS = { Function: ['memoize', 'memoizeIdempotent'] };
const ARRAY_METHODS = ['map', 'flatMap', 'filter'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const callsBinding = (sourceCode: SourceCode, declaration: ESTree.Node | null | undefined, render: ESTree.Node): boolean =>
    (declaration?.type === 'VariableDeclarator' || declaration?.type === 'FunctionDeclaration') && sourceCode.getDeclaredVariables(declaration).some((binding) => Scopes.reads(binding).some((use) => Nodes.call(use) !== undefined && Nodes.closest(use, Nodes.isCallable) === render));

const renders = (sourceCode: SourceCode, node: ESTree.Node, render: ESTree.Node): boolean => {
    const owner = Nodes.closest(node, Nodes.isCallable);
    const parent = owner?.parent;
    const invoked = Nodes.call(owner);
    const memoized = parent?.type === 'CallExpression' && parent.arguments[0] === owner && Members.is(sourceCode, parent.callee, MEMOIZERS);
    const memoInvocation = memoized ? Nodes.call(parent) : undefined;
    const call = parent?.type === 'CallExpression' ? parent : undefined;
    const method = call?.callee;
    const name = Nodes.key(method);
    const receiver = method?.type === 'MemberExpression' ? Nodes.unwrap(method.object) : undefined;
    const binding = receiver === undefined ? undefined : (Scopes.initializer(sourceCode, receiver) ?? receiver);
    const key = call?.arguments[0];
    const freshKey = key !== undefined && (Nodes.isCallable(key) || key.type === 'ObjectExpression' || key.type === 'ArrayExpression');
    const nativeCache = name === 'getOrInsertComputed' && call?.arguments[1] === owner && binding?.type === 'NewExpression' && (Scopes.isGlobal(sourceCode, binding.callee, 'Map') || Scopes.isGlobal(sourceCode, binding.callee, 'WeakMap'));
    const freshCache = nativeCache && binding.arguments.length === 0 && Nodes.contains(render, binding) && Scopes.reads(receiver === undefined ? undefined : Scopes.resolve(sourceCode, receiver)).length <= 1;
    const arrayCallback = call !== undefined && ((key === owner && binding?.type === 'ArrayExpression' && ARRAY_METHODS.includes(name ?? '')) || (call.arguments[1] === owner && Members.is(sourceCode, method, { Array: ARRAY_METHODS })));
    return (
        owner === render ||
        (invoked !== undefined && renders(sourceCode, invoked, render)) ||
        (owner?.type === 'FunctionDeclaration' && callsBinding(sourceCode, owner, render)) ||
        (parent?.type === 'VariableDeclarator' && callsBinding(sourceCode, parent, render)) ||
        (memoInvocation !== undefined && renders(sourceCode, memoInvocation, render)) ||
        (memoized && callsBinding(sourceCode, parent.parent, render)) ||
        (call !== undefined && (arrayCallback || (nativeCache && (freshKey || freshCache))) && renders(sourceCode, call, render))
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
                return constructs ? callbacks.filter(({ value }) => Nodes.contains(value, allocated) && renders(sourceCode, allocated, Nodes.unwrap(value))).map(({ callback }) => ({ node: allocated, messageId: 'allocated', data: { name: sourceCode.getText(allocated.callee), callback } })) : [];
            });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRenderIntlAllocation };
