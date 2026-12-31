import type { ESTree } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { Template } from '#/ast/template';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const EFFECTS = { Effect: ['fail', 'forkScoped', 'never', 'promise', 'sleep', 'succeed', 'suspend', 'sync', 'try', 'tryPromise', 'void'], Stream: /^(?:mk(?:ArrayBuffer|String|Uint8Array)|run(?:Collect|Count|Drain|Fold|ForEach|Head|Last))$/v } satisfies Selector;

const FORKS = ['forkChild', 'forkDetach', 'forkScoped'] as const;
const PROTECTED = { ...Object.fromEntries(FORKS.map((name) => [`Effect.${name}(Effect.uninterruptible($effect))`, `Effect.${name}($effect, { uninterruptible: true })`])), 'Effect.forkIn(Effect.uninterruptible($effect), $scope)': 'Effect.forkIn($effect, $scope, { uninterruptible: true })' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isEffectPipe = (program: Program, stage: ESTree.Node | undefined): boolean => {
    const receiver = Node.receiver(stage?.parent, 'pipe');
    return receiver === undefined || program.is(program.construction(receiver)?.callee, EFFECTS);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const fibers = defineRules(import.meta.url, {
    'no-immediately-closed-fork': {
        type: 'problem',
        description: 'Report a scoped fork followed immediately by closure of its scope',
        messages: { closed: 'Closing the scope immediately after forking can interrupt the fiber before its work runs. Run the work directly or fork in the scope that owns it' },
        uses: { Effect: ['forkScoped'] },
        member: (member, program) => {
            const application = program.application(member);
            const fork = application?.node ?? member;
            const subject = application?.subject;
            const isDeferred = ['startImmediately', 'uninterruptible'].every((field) => program.isOption(application?.rest[0], field, [undefined, false]));
            const next = program.next(Node.sole(program.reads(program.binding(program.result(fork)))) ?? fork);
            const close = next !== undefined && program.is(next.callee, { Effect: ['as', 'asVoid'] }) ? program.next(next.node) : next;
            return (
                subject !== undefined &&
                !Node.is('ObjectExpression', 'SpreadElement')(subject) &&
                !program.isGlobal(subject, 'undefined') &&
                isDeferred &&
                program.is(close?.callee, { Effect: ['scoped'] }) &&
                [fork, next?.node, close?.node].every((stage) => isEffectPipe(program, stage)) && { node: fork, messageId: 'closed' }
            );
        },
    },
    'no-piped-uninterruptible-fork': {
        type: 'problem',
        description: 'Report a fork made uninterruptible after it starts',
        messages: { late: { suggest: 'The fiber can be interrupted before its first step makes it uninterruptible, pass `{ uninterruptible: true }` to `{{name}}`' } },
        uses: { Effect: ['uninterruptible'] },
        member: (member, program) => {
            const application = program.application(member);
            const fork = application?.subject === undefined ? undefined : program.next(application.node);
            const options = fork?.rest[program.is(fork.callee, { Effect: ['forkIn'] }) ? 1 : 0];
            return (
                fork !== undefined &&
                program.is(fork.callee, { Effect: [...FORKS, 'forkIn'] }) &&
                program.isOption(options, 'startImmediately', [undefined, false]) &&
                program.property(options, 'uninterruptible') === null && { node: fork.node, messageId: 'late', data: { name: program.source.getText(fork.callee) }, to: Template.rewrite(program, fork.node, PROTECTED) }
            );
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { fibers };
