import type { ESTree } from '@oxlint/plugins';
import { Components } from '#/ast/components';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIFECYCLE = ['parts', 'update', 'view'];
const INTL = new Set(['Intl', 'globalThis']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRenderIntlAllocation = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report an `Intl` formatter constructed on every render',
    messages: {
        allocated: '`{{name}}` constructs an `Intl` formatter inside `{{callback}}` on every run, cache or memoize it outside render',
    },
    check: {
        Program: (_, { sourceCode }) => {
            const callbacks = Components.callbacks(sourceCode, LIFECYCLE);
            return (callbacks.length === 0 ? [] : Scopes.globals(sourceCode, INTL)).flatMap((global) => {
                const { parent } = global;
                const intl = parent?.type === 'MemberExpression' && parent.object === global && Nodes.key(parent) === 'Intl' ? parent : undefined;
                const root = global.type === 'Identifier' && global.name === 'globalThis' ? intl : global;
                const member = root?.parent;
                const allocated = member?.type === 'MemberExpression' && member.object === root && member.parent.type === 'NewExpression' && member.parent.callee === member ? member.parent : undefined;
                const isCached =
                    allocated !== undefined &&
                    Nodes.closest(allocated, (ancestor): ancestor is ESTree.CallExpression => {
                        const [first, second] = ancestor.type === 'CallExpression' ? ancestor.arguments : [];
                        const callee = ancestor.type === 'CallExpression' ? ancestor.callee : undefined;
                        const receiver = callee?.type === 'MemberExpression' && Nodes.key(callee) === 'getOrInsertComputed' ? Scopes.resolve(sourceCode, callee.object) : undefined;
                        const isModuleMap = receiver !== undefined && Scopes.isModuleLevel(receiver) && second !== undefined && Nodes.contains(second, allocated);
                        const isMemoized = Members.is(sourceCode, callee, { Function: ['memoize'] }) && first !== undefined && Nodes.contains(first, allocated);
                        return isModuleMap || isMemoized;
                    }) !== undefined;
                return allocated === undefined || isCached ? [] : callbacks.filter(({ value }) => Nodes.contains(value, allocated)).map(({ callback }) => ({ node: allocated, messageId: 'allocated', data: { name: sourceCode.getText(allocated.callee), callback } }));
            });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRenderIntlAllocation };
