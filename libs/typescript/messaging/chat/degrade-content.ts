import { Array, Match, Result, String } from 'effect';
import type { ChatAdapter } from 'effect/chat';

// --- [OPERATIONS] ----------------------------------------------------------------------

const degradeContent = ({ capabilities, limits, platform }: ChatAdapter.Descriptor, { markdown, replyTo, files = [], actions = [] }: Parameters<ChatAdapter.Ops['post']>[1]) => {
    const reply = Result.liftPredicate(
        replyTo,
        (quoted) => quoted === undefined || capabilities.has('replyTo'),
        () => ({ capability: 'replyTo', notes: [] }) as const,
    );
    const attached = Result.liftPredicate(
        files,
        ({ length }) => length === 0 || capabilities.has('files'),
        (lost) => ({ capability: 'files', notes: [`Attachments unavailable on ${platform}: ${lost.map(({ name }) => name).join(', ')}`] }) as const,
    );
    const [, placed] = Array.mapAccum(actions, limits.actionsPerMessage ?? 0, (left, action) => {
        const refusal = Match.valueTags(action, {
            LinkButton: ({ label, url }) => ({ capability: 'buttons', notes: [`- [${label}](${url})`] }) as const,
            Button: ({ label }) => ({ capability: 'buttons', notes: [`- ${label}`] }) as const,
            Select: ({ placeholder = 'Options', options }) => ({ capability: 'selects', notes: [`- ${placeholder}: ${options.map(({ label }) => label).join(', ')}`] }) as const,
        });
        const fits = left > 0 && capabilities.has(refusal.capability);
        return [fits ? left - 1 : left, fits ? Result.succeed(action) : Result.fail(refusal)];
    });
    const refused = Array.getFailures([reply, attached, ...placed]);
    return {
        content: { markdown: [markdown, refused.flatMap(({ notes }) => notes).join('\n')].filter(String.isNonEmpty).join('\n\n'), replyTo: Result.getOrUndefined(reply), files: Result.getOrElse(attached, () => []), actions: Array.getSuccesses(placed) },
        degraded: Array.dedupe(refused.map(({ capability }) => capability)),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { degradeContent };
