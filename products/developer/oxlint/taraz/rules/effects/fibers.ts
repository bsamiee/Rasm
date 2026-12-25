import type { ESTree } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Nodes } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const EFFECTS = { Effect: ['fail', 'forkScoped', 'never', 'promise', 'sleep', 'succeed', 'suspend', 'sync', 'try', 'tryPromise', 'void'], Stream: /^(?:mk(?:ArrayBuffer|String|Uint8Array)|run(?:Collect|Count|Drain|Fold|ForEach|Head|Last))$/v };
const FORKS = ['forkChild', 'forkDetach', 'forkScoped'];
const PROTECTED = { ...Object.fromEntries(FORKS.map((name) => [`Effect.${name}(Effect.uninterruptible($effect))`, `Effect.${name}($effect, { uninterruptible: true })`])), 'Effect.forkIn(Effect.uninterruptible($effect), $scope)': 'Effect.forkIn($effect, $scope, { uninterruptible: true })' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isEffectPipe = (program: Program, stage: ESTree.Node | undefined): boolean => {
    const receiver = Nodes.receiver(stage?.parent, 'pipe');
    return receiver === undefined || program.is(Nodes.head(program.origin(receiver)), EFFECTS);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const fibers = defineRules(import.meta.url, {
    'no-immediately-closed-fork': {
        type: 'problem',
        description: 'Report a scoped fork followed immediately by closure of its scope',
        messages: { closed: 'Closing the scope immediately after forking can interrupt the fiber before its work runs. Run the work directly or fork in the scope that owns it' },
        uses: { Effect: ['forkScoped'] },
        member: (member, program) => {
            const call = Nodes.call(member);
            const curried = Nodes.call(call);
            const applied = program.applied(member);
            const fork = curried ?? applied?.node;
            const subject = curried === undefined ? applied?.subject : curried.arguments[0];
            const options = curried === undefined ? applied?.rest[0] : call?.arguments[0];
            const isDeferred = ['startImmediately', 'uninterruptible'].every((field) => {
                const configured = program.property(options, field);
                const known = program.value(configured);
                return configured === null || (known !== undefined && (known.value === false || known.value === undefined));
            });
            const [read, ...others] = fork === undefined ? [] : program.reads(program.bound(program.result(fork)));
            const held = others.length === 0 ? (read ?? fork) : fork;
            const next = held && program.next(held);
            const close = next !== undefined && program.is(next.callee, { Effect: ['as', 'asVoid'] }) ? program.next(next.node) : next;
            return (
                fork !== undefined &&
                subject !== undefined &&
                !Nodes.is('ObjectExpression', 'SpreadElement')(subject) &&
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
            const applied = program.applied(member);
            const fork = applied?.subject === undefined ? undefined : program.next(applied.node);
            const callee = program.origin(fork?.callee);
            const operation = Nodes.head(callee);
            const options = (Nodes.as(callee, 'CallExpression')?.arguments ?? fork?.rest)?.[program.is(operation, { Effect: ['forkIn'] }) ? 1 : 0];
            const start = program.property(options, 'startImmediately');
            const isDeferred = start === null || Nodes.isLiteral(start, false) || program.isGlobal(start, 'undefined');
            return (
                fork !== undefined &&
                operation !== undefined &&
                program.is(operation, { Effect: [...FORKS, 'forkIn'] }) &&
                isDeferred &&
                program.property(options, 'uninterruptible') === null && { node: fork.node, messageId: 'late', data: { name: program.text(operation) }, to: Edits.rewrite(program, fork.node, PROTECTED) }
            );
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { fibers };
