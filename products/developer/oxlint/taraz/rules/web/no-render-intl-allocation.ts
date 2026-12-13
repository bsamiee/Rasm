import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Components } from '#/ast/components';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIFECYCLE = ['head', 'onPropsChange', 'parts', 'subscriptions', 'update', 'view'];
const INTL = new Set(['Intl', 'globalThis', 'window', 'self']);
const FORMATTERS = new Set(Object.getOwnPropertyNames(Intl).filter((name) => /^[A-Z]/u.test(name) && name !== Intl.Locale.name));
const CALLABLE = new Set([Intl.Collator.name, Intl.DateTimeFormat.name, Intl.NumberFormat.name]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const fresh = Nodes.is('ArrayExpression', 'ArrowFunctionExpression', 'FunctionExpression', 'ObjectExpression');
const freshKey = (sourceCode: SourceCode, key: ESTree.Node | undefined, evaluates: (node: ESTree.Node) => boolean): boolean => {
    const origin = Scopes.origin(sourceCode, key);
    const createsLocale = origin?.type === 'NewExpression' && origin.callee.type === 'MemberExpression' && Nodes.key(origin.callee) === Intl.Locale.name && Scopes.isGlobal(sourceCode, origin.callee.object, 'Intl');
    return (fresh(origin) || createsLocale) && (origin === key || evaluates(origin));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRenderIntlAllocation = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report an Intl formatter constructed during render',
    messages: {
        allocated: '`{{name}}` constructs an Intl formatter during `{{callback}}`, reuse a formatter or cache it by a stable key',
    },
    check: {
        Program: (_, { sourceCode }) => {
            const callbacks = Components.callbacks(sourceCode, LIFECYCLE).map((lifecycle) => {
                const evaluates = (node: ESTree.Node) => Components.evaluates(node, lifecycle.value, (owner) => Components.calls(sourceCode, owner, lifecycle));
                return {
                    callback: lifecycle.callback,
                    allocates: (node: ESTree.Node) =>
                        Components.evaluates(node, lifecycle.value, (owner) => {
                            const call = owner.parent?.type === 'CallExpression' ? owner.parent : undefined;
                            const memo = call?.arguments[0] === owner && Members.is(sourceCode, call.callee, { Function: ['memoize', 'memoizeIdempotent'] }) ? call : undefined;
                            const method = call?.callee;
                            const receiver = method?.type === 'MemberExpression' && Nodes.key(method) === 'getOrInsertComputed' && call?.arguments[1] === owner ? method.object : undefined;
                            const cache = Scopes.origin(sourceCode, receiver);
                            const local = cache?.type === 'NewExpression' && cache.arguments.length === 0 && evaluates(cache) && Scopes.reads(receiver === undefined ? undefined : Scopes.resolve(sourceCode, receiver)).length <= 1;
                            const misses = cache?.type === 'NewExpression' && (Scopes.isGlobal(sourceCode, cache.callee, 'Map') || Scopes.isGlobal(sourceCode, cache.callee, 'WeakMap')) && (local || freshKey(sourceCode, call?.arguments[0], evaluates));
                            const reusable = memo !== undefined && !evaluates(memo);
                            return [...Components.calls(sourceCode, memo ?? owner, lifecycle).filter((site) => !reusable || freshKey(sourceCode, site.arguments[0], evaluates)), ...(misses ? [call] : [])];
                        }),
                };
            });
            return (callbacks.length === 0 ? [] : Scopes.globals(sourceCode, INTL)).flatMap((global) => {
                const { parent } = global;
                const qualified = parent?.type === 'MemberExpression' && parent.object === global && Nodes.key(parent) === 'Intl' ? parent : undefined;
                const intl = global.type === 'Identifier' && global.name === 'Intl' ? global : qualified;
                return (intl === undefined ? [] : Scopes.uses(sourceCode, intl)).flatMap((namespace) => {
                    const member = namespace.parent;
                    const name = member?.type === 'MemberExpression' && member.object === namespace ? Nodes.key(member) : undefined;
                    return member === null || name === undefined || !FORMATTERS.has(name)
                        ? []
                        : Scopes.uses(sourceCode, member).flatMap((factory) => {
                              const allocated = factory.parent;
                              const constructs = (allocated?.type === 'NewExpression' || (allocated?.type === 'CallExpression' && CALLABLE.has(name))) && allocated.callee === factory;
                              return constructs ? callbacks.filter(({ allocates }) => allocates(allocated)).map(({ callback }) => ({ node: allocated, messageId: 'allocated', data: { name: sourceCode.getText(allocated.callee), callback } })) : [];
                          });
                });
            });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRenderIntlAllocation };
