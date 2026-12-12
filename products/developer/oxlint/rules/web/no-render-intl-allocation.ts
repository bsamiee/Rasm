import { defineRule, type ESTree } from '@oxlint/plugins';
import { Components } from '#/ast/components';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIFECYCLE = ['parts', 'update', 'view'];
const INTL = new Set(['Intl', 'globalThis']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const intlAllocation = (global: ESTree.Node): ESTree.NewExpression | undefined => {
    const isGlobalThis = global.type === 'Identifier' && global.name === 'globalThis';
    if (isGlobalThis && (global.parent.type !== 'MemberExpression' || global.parent.object !== global || Nodes.key(global.parent) !== 'Intl')) {
        return undefined;
    }
    const root = isGlobalThis ? global.parent : global;
    const member = root.parent;
    if (member?.type === 'MemberExpression' && member.object === root && member.parent.type === 'NewExpression' && member.parent.callee === member) {
        return member.parent;
    }
    return undefined;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRenderIntlAllocation = defineRule({
    meta: {
        type: 'problem',
        messages: {
            allocated: '`{{name}}` constructs an `Intl` formatter inside `{{callback}}` on every run, cache or memoize it outside render',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () => {
                const callbacks = Components.callbacks(sourceCode, LIFECYCLE);
                if (callbacks.length === 0) {
                    return;
                }
                Scopes.globals(sourceCode, INTL).forEach((global) => {
                    const allocation = intlAllocation(global);
                    if (allocation === undefined) {
                        return;
                    }
                    const isCached =
                        Nodes.closest(allocation, (ancestor): ancestor is ESTree.CallExpression => {
                            if (ancestor.type !== 'CallExpression' || ancestor.callee.type !== 'MemberExpression' || Nodes.key(ancestor.callee) !== 'getOrInsertComputed') {
                                return false;
                            }
                            const [, factory] = ancestor.arguments;
                            if (factory === undefined || !Nodes.contains(factory, allocation)) {
                                return false;
                            }
                            const receiver = Scopes.resolve(sourceCode, ancestor.callee.object);
                            return receiver !== undefined && Scopes.isModuleLevel(receiver);
                        }) !== undefined;
                    if (isCached) {
                        return;
                    }
                    callbacks.filter(({ value }) => Nodes.contains(value, allocation)).forEach(({ callback }) => context.report({ node: allocation, messageId: 'allocated', data: { name: sourceCode.getText(allocation.callee), callback } }));
                });
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRenderIntlAllocation };
