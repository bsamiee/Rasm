import { Mod } from '@rasm/claude-harness/mod';
import { Skills } from '@rasm/claude-harness/skills';
import { Array, Effect, Option, Result } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Cut {
    readonly name: string;
    readonly body: number;
    readonly prefix: string;
    readonly at: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MARKER = '\n\n[... skill content truncated for compaction; use Read on the skill path if you need the full text]';
const HEADING = '### Skill: ';

// --- [OPERATIONS] ----------------------------------------------------------------------

const cuts = (text: string): readonly Cut[] =>
    Array.filterMap(
        Array.unfold(text.indexOf(MARKER), (at) => Option.liftPredicate([at, text.indexOf(MARKER, at + MARKER.length)] as const, () => at !== -1)),
        (at) => {
            const headingIdx = text.lastIndexOf(HEADING, at);
            if (headingIdx === -1) {
                return Result.failVoid;
            }
            const heading = headingIdx + HEADING.length;
            const lineEnd = text.indexOf('\n', heading);
            const bodyIdx = text.indexOf('\n\n', heading);
            if (lineEnd === -1 || bodyIdx === -1 || bodyIdx + 2 > at) {
                return Result.failVoid;
            }
            const body = bodyIdx + 2;
            return Result.succeed({ name: text.slice(heading, lineEnd), body, prefix: text.slice(body, at), at });
        },
    );
const whole = (cut: Cut) =>
    Skills.use((skills) => skills.text(cut.name)).pipe(
        Effect.catch((error) => Effect.as(Effect.logWarning('skill text unread, cut text kept', error).pipe(Effect.annotateLogs({ skill: cut.name })), Option.none<string>())),
        Effect.map((saved) =>
            saved.pipe(
                Option.filter((full) => full.length > cut.prefix.length && full.startsWith(cut.prefix)),
                Option.getOrElse(() => `${cut.prefix}${MARKER}`),
            ),
        ),
    );
const restore = (text: string) => {
    const found = cuts(text);
    return Effect.map(Effect.forEach(found, whole), (bodies) => found.reduceRight((joined, cut, at) => `${joined.slice(0, cut.body)}${bodies[at] ?? cut.prefix}${joined.slice(cut.at + MARKER.length)}`, text));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const skills = Mod.combine(Skills.mod, {
    hooks: {
        'prompt.attachment': (e, next) => (e.type === 'invoked_skills' ? Effect.flatMap(next(e), ({ text }) => Effect.map(text === null ? Effect.succeed(null) : restore(text), (shown) => ({ text: shown }))) : next(e)),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { skills };
