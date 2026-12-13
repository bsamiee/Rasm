import type { ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ADD = new Set(['addEventListener', 'addListener', 'on', 'prependListener']);
const REMOVE = new Set(['off', 'removeEventListener', 'removeListener']);
const HOSTS = new Set(['document', 'globalThis', 'process', 'self', 'window']);
const DETACHERS = new Set(['once', 'signal']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const removed = (node: ESTree.Node): ESTree.Node | undefined =>
    node.type === 'CallExpression' && node.callee.type === 'MemberExpression' && REMOVE.has(Nodes.key(node.callee) ?? '') ? node.arguments[1] : undefined;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUndetachedListener = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a listener on a global host that outlives its owner',
    messages: {
        attached: 'The listener on `{{target}}` outlives its owner, register it with `{ signal }` or remove it by the same function',
        unmatched: 'A new function never matches the one registered, pass the registered function',
    },
    check: {
        CallExpression: (node) => {
            const handler = removed(node);
            return Nodes.isCallable(handler) ? [{ node: handler, messageId: 'unmatched' }] : [];
        },
        Program: (program, { sourceCode }) => {
            const attached = Scopes.globals(sourceCode, HOSTS).flatMap((target) => {
                const call = Nodes.call(target.parent);
                const isAttached = call !== undefined && ADD.has(Nodes.key(target.parent) ?? '') && Nodes.closest(call, Nodes.isCallable) !== undefined;
                const [, handler, options] = isAttached ? call.arguments : [];
                const isDetached =
                    options !== undefined &&
                    (options.type !== 'ObjectExpression' || options.properties.some((property) => property.type === 'SpreadElement' || (DETACHERS.has(Nodes.key(property) ?? '') && Scopes.value(sourceCode, property.value)?.value !== false)));
                return isAttached && handler !== undefined && !isDetached ? [{ call, target, handler }] : [];
            });
            const handlers = attached.length === 0 ? [] : Nodes.all(sourceCode, program, { matches: (held) => removed(held) !== undefined }).flatMap((held) => removed(held) ?? []);
            return attached
                .filter(({ handler }) => !handlers.some((held) => Nodes.equal(sourceCode, held, handler)))
                .map(({ call, target }) => ({ node: call, messageId: 'attached', data: { target: sourceCode.getText(target) } }));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUndetachedListener };
