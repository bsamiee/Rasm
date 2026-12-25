import { Array, Match, Result, String } from 'effect';
import type { ChatAdapter } from 'effect/chat';

// --- [OPERATIONS] ----------------------------------------------------------------------

const degradeContent = ({ capabilities, limits, platform }: ChatAdapter.Descriptor, { markdown, replyTo, files = [], actions = [] }: Parameters<ChatAdapter.Ops['post']>[1]) => {
    const reply = Result.liftPredicate(
        replyTo,
        (quoted) => quoted === undefined || capabilities.has('replyTo'),
        () => ({ capability: 'replyTo', notes: [] }) as const,
    );
    const fileResult = Result.liftPredicate(
        files,
        ({ length }) => length === 0 || capabilities.has('files'),
        (droppedFiles) => ({ capability: 'files', notes: [`Attachments unavailable on ${platform}: ${droppedFiles.map(({ name }) => name).join(', ')}`] }) as const,
    );
    const [, actionResults] = Array.mapAccum(actions, limits.actionsPerMessage ?? 0, (remainingActions, action) => {
        const refusal = Match.valueTags(action, {
            LinkButton: ({ label, url }) => ({ capability: 'buttons', notes: [`- [${label}](${url})`] }) as const,
            Button: ({ label }) => ({ capability: 'buttons', notes: [`- ${label}`] }) as const,
            Select: ({ placeholder = 'Options', options }) => ({ capability: 'selects', notes: [`- ${placeholder}: ${options.map(({ label }) => label).join(', ')}`] }) as const,
        });
        const isPlaced = remainingActions > 0 && capabilities.has(refusal.capability);
        return [isPlaced ? remainingActions - 1 : remainingActions, isPlaced ? Result.succeed(action) : Result.fail(refusal)];
    });
    const refusals = Array.getFailures([reply, fileResult, ...actionResults]);
    return {
        content: { markdown: [markdown, refusals.flatMap(({ notes }) => notes).join('\n')].filter(String.isNonEmpty).join('\n\n'), replyTo: Result.getOrUndefined(reply), files: Result.getOrElse(fileResult, () => []), actions: Array.getSuccesses(actionResults) },
        degraded: Array.dedupe(refusals.map(({ capability }) => capability)),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { degradeContent };
