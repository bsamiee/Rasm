import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EFFECTS = {
    Effect: ['fail', 'forkScoped', 'never', 'promise', 'sleep', 'succeed', 'suspend', 'sync', 'try', 'tryPromise', 'void'],
    Stream: /^(?:mk(?:ArrayBuffer|String|Uint8Array)|run(?:Collect|Count|Drain|Fold|ForEach|Head|Last))$/u,
};
const DEFERRED = new Set(['forkChild', 'forkDetach', 'forkIn', 'forkScoped']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const usesEffectPipe = (sourceCode: SourceCode, stage: ESTree.Node | undefined): boolean => {
    const parent = stage?.parent;
    const callee = parent?.type === 'CallExpression' ? parent.callee : undefined;
    const receiver = callee?.type === 'MemberExpression' && Nodes.key(callee) === 'pipe' ? callee.object : undefined;
    const original = Scopes.origin(sourceCode, receiver);
    return receiver === undefined || Members.is(sourceCode, Nodes.head(original), EFFECTS);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const fibers = Rule.family(import.meta.url, {
    'no-immediately-closed-fork': {
        type: 'problem',
        description: 'Report a scoped fork followed immediately by closure of its scope',
        messages: { closed: 'Closing the scope immediately after forking can interrupt the fiber before its work runs. Run the work directly or fork in the scope that owns it' },
        members: [
            [
                { Effect: ['forkScoped'] },
                (member, { sourceCode }) => {
                    const call = Nodes.call(member);
                    const curried = Nodes.call(call);
                    const applied = Pipes.applied(sourceCode, member);
                    const fork = curried ?? applied?.node;
                    const subject = curried === undefined ? applied?.subject : curried.arguments[0];
                    const options = curried === undefined ? applied?.rest[0] : call?.arguments[0];
                    const declaration = fork === undefined ? undefined : Pipes.result(sourceCode, fork).parent;
                    const [reader] =
                        declaration?.type === 'VariableDeclarator' && declaration.parent.type === 'VariableDeclaration' && declaration.parent.kind === 'const' && declaration.id.type === 'Identifier'
                            ? sourceCode.getDeclaredVariables(declaration).flatMap((variable) => {
                                  const reads = Scopes.reads(variable);
                                  return reads.length === 1 ? reads : [];
                              })
                            : [];
                    const next = fork === undefined ? undefined : Pipes.next(sourceCode, reader ?? fork);
                    const close = next !== undefined && Members.is(sourceCode, next.callee, { Effect: ['as', 'asVoid'] }) ? Pipes.next(sourceCode, next.node) : next;
                    const stated = Scopes.value(sourceCode, options);
                    const deferred =
                        options === undefined ||
                        (stated !== undefined && stated.value === undefined) ||
                        ['startImmediately', 'uninterruptible'].every((field) => {
                            const configured = Scopes.property(sourceCode, options, field);
                            const value = Scopes.value(sourceCode, configured);
                            return configured === null || (value !== undefined && (value.value === false || value.value === undefined));
                        });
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
                },
            ],
        ],
    },
    'no-piped-uninterruptible-fork': {
        type: 'problem',
        description: 'Report a fork made uninterruptible after it starts',
        messages: {
            late: 'The fiber can be interrupted before its first step makes it uninterruptible, pass `{ uninterruptible: true }` to `{{name}}`',
        },
        members: [
            [
                { Effect: ['uninterruptible'] },
                (member, { sourceCode }) => {
                    const applied = Pipes.applied(sourceCode, member);
                    const fork = applied === undefined ? undefined : Pipes.next(sourceCode, applied.node);
                    const callee = Scopes.origin(sourceCode, fork?.callee);
                    const operation = Members.of(sourceCode, Nodes.head(callee));
                    const options = (callee?.type === 'CallExpression' ? callee.arguments : fork?.rest)?.[operation?.name === 'forkIn' ? 1 : 0];
                    const start = Scopes.property(sourceCode, options, 'startImmediately');
                    const deferred = start === null || (start !== undefined && (Nodes.isLiteral(start, false) || Scopes.isGlobal(sourceCode, start, 'undefined')));
                    const stated = Scopes.value(sourceCode, options);
                    const defaults = options === undefined || (stated !== undefined && stated.value === undefined);
                    return applied?.subject !== undefined && fork !== undefined && callee !== undefined && operation?.module === 'Effect' && DEFERRED.has(operation.name) && (defaults || (deferred && Scopes.property(sourceCode, options, 'uninterruptible') === null))
                        ? [{ node: fork.node, messageId: 'late', data: { name: sourceCode.getText(Nodes.head(callee) ?? callee) } }]
                        : [];
                },
            ],
        ],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { fibers };
