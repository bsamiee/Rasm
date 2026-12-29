import { Engine } from '@rasm/claude-mods/session/engine';
import { Store } from '@rasm/claude-mods/session/store';
import { Array, Cause, Context, Effect, Layer, Option, Record, Result, Schema, String } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const BYTES = 2 * 1024 * 1024;
const SECTION = /(?<head>^### Skill: (?<name>[^\n]+)\n(?:[^\n]+\n)*\n)(?<body>(?:(?!^### Skill: ).)*)/gmsv;
const BRACKETED = /(?:^|\n\n)\[[^\n]*\](?=\n|$)/gv;
const ENCODER = new TextEncoder();

// --- [TYPES] ---------------------------------------------------------------------------

const Texts = Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, text: Schema.String }));

class SkillTexts extends Context.Service<SkillTexts>()('@rasm/dreamweave/hooks/skill-texts/SkillTexts', {
    make: Effect.gen(function* () {
        const [engine, store] = yield* Effect.all([Engine, Store]);
        const key = `${engine.plugin.name}:skills`;
        const saved = store.get(key, Texts).pipe(
            Effect.tapError((error) => Effect.logWarning('skill texts unread', Cause.fail(error))),
            Effect.orElseSucceed(Option.none),
            Effect.map((stored) =>
                Record.fromIterableWith(
                    Option.getOrElse(stored, () => []),
                    ({ name, text }) => [name, text],
                ),
            ),
        );
        return {
            save: (name: string, text: string) =>
                store
                    .update(key, Texts, (stored) => {
                        const others = Option.getOrElse(stored, () => []).filter((entry) => entry.name !== name);
                        const [, entriesWithinLimit] = Array.mapAccum([{ name, text }, ...others], 0, (used, entry) => {
                            const total = used + ENCODER.encode(entry.text).byteLength;
                            return total <= BYTES ? [total, [entry]] : [used, []];
                        });
                        return Option.some(entriesWithinLimit.flat());
                    })
                    .pipe(Effect.when(Effect.succeed(name !== '')), Effect.ignore({ log: 'Warn', message: 'skill text not stored' }), Effect.annotateLogs({ skill: name })),
            restore: Effect.fnUntraced(function* (attachment: string) {
                const texts = yield* saved;
                const sections = attachment
                    .matchAll(SECTION)
                    .map(({ groups: { head = '', name = '', body = '' } = {}, index }) => {
                        const full = Option.map(Record.get(texts, name), String.trimEnd);
                        const completed = Option.flatMap(full, (text) => complete(body, text));
                        return { index, head, name, full, body: Option.getOrElse(completed, () => body) };
                    })
                    .toArray();
                const [whole, cut] = Array.partition(
                    sections.filter(({ full }) => Option.isSome(full)),
                    ({ name, body, full }) => (Option.exists(full, (text) => body.startsWith(text)) ? Result.succeed(name) : Result.fail(name)),
                );
                yield* Array.isReadonlyArrayEmpty(cut) ? Effect.void : Effect.logWarning('skills neither whole nor cut at a bracketed line').pipe(Effect.annotateLogs({ skills: cut.join(', ') }));
                const lead = attachment.slice(0, sections[0]?.index);
                const closing = Array.isReadonlyArrayEmpty(whole) ? [] : [`\n\nThese skills stand whole above and need no reload: ${whole.join(', ')}.`];
                return [lead, ...sections.map(({ head, body }) => head + body), ...closing].join('');
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const complete = (body: string, full: string) =>
    Option.map(
        Array.findFirst(body.matchAll(BRACKETED), (match) => full.startsWith(body.slice(0, match.index)) && !full.startsWith(body.slice(0, match.index + match[0].length))),
        (match) => full + body.slice(match.index + match[0].length),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { SkillTexts };
