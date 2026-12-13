import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EFFECTS = { Effect: ['fail', 'forkScoped', 'never', 'promise', 'sleep', 'succeed', 'suspend', 'sync', 'try', 'tryPromise', 'void'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const usesEffectPipe = (sourceCode: SourceCode, stage: ESTree.Node | undefined): boolean => {
    const parent = stage?.parent;
    const callee = parent?.type === 'CallExpression' ? parent.callee : undefined;
    const receiver = callee?.type === 'MemberExpression' && Nodes.key(callee) === 'pipe' ? callee.object : undefined;
    const original = receiver === undefined ? undefined : Nodes.unwrap(Scopes.initializer(sourceCode, receiver) ?? receiver);
    return original === undefined || Members.is(sourceCode, original.type === 'CallExpression' ? original.callee : original, EFFECTS);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noImmediatelyClosedFork = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a scoped fork followed immediately by closure of its scope',
    messages: { closed: 'Closing the scope immediately after forking can interrupt the fiber before its work runs. Run the work directly or fork in the scope that owns it' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['forkScoped'] }).flatMap((member) => {
                const call = Nodes.call(member);
                const curried = Nodes.call(call);
                const applied = Pipes.applied(sourceCode, member);
                const fork = curried ?? applied?.node;
                const subject = curried === undefined ? applied?.subject : curried.arguments[0];
                const options = curried === undefined ? applied?.rest[0] : call?.arguments[0];
                const next = fork === undefined ? undefined : Pipes.next(sourceCode, fork);
                const close = next !== undefined && Members.is(sourceCode, next.callee, { Effect: ['asVoid'] }) ? Pipes.next(sourceCode, next.node) : next;
                const deferred =
                    options === undefined ||
                    Scopes.isGlobal(sourceCode, options, 'undefined') ||
                    (options.type === 'ObjectExpression' &&
                        options.properties.every(
                            (property) =>
                                property.type === 'Property' &&
                                !property.computed &&
                                !property.method &&
                                property.kind === 'init' &&
                                Nodes.key(property) !== '__proto__' &&
                                (!['startImmediately', 'uninterruptible'].includes(Nodes.key(property) ?? '') || Nodes.isLiteral(property.value, false) || Scopes.isGlobal(sourceCode, property.value, 'undefined')),
                        ));
                return fork !== undefined &&
                    subject !== undefined &&
                    subject.type !== 'ObjectExpression' &&
                    subject.type !== 'SpreadElement' &&
                    !Scopes.isGlobal(sourceCode, subject, 'undefined') &&
                    deferred &&
                    Members.is(sourceCode, close?.callee, { Effect: ['scoped'] }) &&
                    usesEffectPipe(sourceCode, fork) &&
                    usesEffectPipe(sourceCode, next?.node) &&
                    usesEffectPipe(sourceCode, close?.node)
                    ? [{ node: fork, messageId: 'closed' }]
                    : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noImmediatelyClosedFork };
