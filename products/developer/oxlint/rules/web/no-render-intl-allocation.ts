import { defineRule, type ESTree, type SourceCode } from '@oxlint/plugins';
import { Components } from '#/ast/components';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIFECYCLE = ['parts', 'update', 'view'];
const INTL = new Set(['Intl', 'globalThis']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const intlAllocation = (global: ESTree.Node): ESTree.NewExpression | undefined => {
    const isGlobalThis = global.type === 'Identifier' && global.name === 'globalThis';
    const globalIntl = global.parent?.type === 'MemberExpression' && global.parent.object === global && Nodes.key(global.parent) === 'Intl' ? global.parent : undefined;
    const root = isGlobalThis ? globalIntl : global;
    const member = root?.parent;
    return member?.type === 'MemberExpression' && member.object === root && member.parent.type === 'NewExpression' && member.parent.callee === member ? member.parent : undefined;
};

const isModuleMapCache = (sourceCode: SourceCode, call: ESTree.CallExpression, allocation: ESTree.NewExpression): boolean => {
    const receiver = call.callee.type === 'MemberExpression' && Nodes.key(call.callee) === 'getOrInsertComputed' ? Scopes.resolve(sourceCode, call.callee.object) : undefined;
    return receiver !== undefined && Scopes.isModuleLevel(receiver) && call.arguments[1] !== undefined && Nodes.contains(call.arguments[1], allocation);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRenderIntlAllocation = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report an `Intl` formatter constructed on every render', recommended: 'recommended' },
        messages: {
            allocated: '`{{name}}` constructs an `Intl` formatter inside `{{callback}}` on every run, cache or memoize it outside render',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () => {
                const callbacks = Components.callbacks(sourceCode, LIFECYCLE);
                (callbacks.length === 0 ? [] : Scopes.globals(sourceCode, INTL))
                    .flatMap((global) => {
                        const allocation = intlAllocation(global);
                        const isCached =
                            allocation !== undefined &&
                            Nodes.closest(
                                allocation,
                                (ancestor): ancestor is ESTree.CallExpression =>
                                    ancestor.type === 'CallExpression' && (isModuleMapCache(sourceCode, ancestor, allocation) || (Members.is(sourceCode, ancestor.callee, { Function: ['memoize'] }) && ancestor.arguments[0] !== undefined && Nodes.contains(ancestor.arguments[0], allocation))),
                            ) !== undefined;
                        return allocation === undefined || isCached ? [] : callbacks.filter(({ value }) => Nodes.contains(value, allocation)).map(({ callback }) => ({ node: allocation, callback }));
                    })
                    .forEach(({ node, callback }) => context.report({ node, messageId: 'allocated', data: { name: sourceCode.getText(node.callee), callback } }));
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRenderIntlAllocation };
