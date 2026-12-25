import { Engine } from '@rasm/claude-mods/session/engine';
import { Store } from '@rasm/claude-mods/session/store';
import { Array, Cause, Context, Effect, Layer, Option, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const LIMITS = { bytes: 2 * 1024 * 1024, count: 16 } as const;
const CUT = /(?<head>### Skill: (?<name>[^\n]+)\n(?:[^\n]+\n)*\n)(?<prefix>(?:(?!### Skill: ).)*?)\n\n\[\.\.\. skill content truncated for compaction; use Read on the skill path if you need the full text\]/gsv;
const ENCODER = new TextEncoder();

// --- [TYPES] ---------------------------------------------------------------------------

const Texts = Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, text: Schema.String }));

class SkillTexts extends Context.Service<SkillTexts>()('@rasm/dreamweave/hooks/skill-texts/SkillTexts', {
    make: Effect.gen(function* () {
        const [engine, store] = yield* Effect.all([Engine, Store]);
        const key = `${engine.plugin.name}:skills`;
        return {
            save: (name: string, text: string) =>
                store
                    .update(key, Texts, (held) => {
                        const others = Option.getOrElse(held, Array.empty<(typeof Texts.Type)[number]>).filter((entry) => entry.name !== name);
                        const [, kept] = Array.mapAccum([{ name, text }, ...others], 0, (used, entry) => {
                            const total = used + ENCODER.encode(entry.text).byteLength;
                            return total <= LIMITS.bytes ? [total, [entry]] : [used, []];
                        });
                        return Option.some(kept.flat().slice(0, LIMITS.count));
                    })
                    .pipe(Effect.when(Effect.succeed(name !== '')), Effect.ignore({ log: 'Warn', message: 'skill text not stored' }), Effect.annotateLogs({ skill: name })),
            restore: Effect.fnUntraced(function* (attachment: string | null) {
                const held =
                    (attachment ?? '').search(CUT) === -1
                        ? Option.none()
                        : yield* store.get(key, Texts).pipe(
                              Effect.tapError((error) => Effect.logWarning('skill texts unread', Cause.fail(error))),
                              Effect.orElseSucceed(Option.none),
                          );
                const saved = Record.fromIterableBy(Option.getOrElse(held, Array.empty<(typeof Texts.Type)[number]>), Struct.get('name'));
                const restored = attachment?.replaceAll(CUT, (cut, head: string, name: string, prefix: string) => {
                    const full = saved[name]?.text ?? '';
                    return full.length > prefix.length && full.startsWith(prefix) ? head + full : cut;
                });
                return restored ?? null;
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SkillTexts };
