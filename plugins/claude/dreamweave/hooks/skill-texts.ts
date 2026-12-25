import { Engine } from '@rasm/claude-mods/session/engine';
import { Store } from '@rasm/claude-mods/session/store';
import { Array, Cause, Context, Effect, HashSet, Layer, Option, Record, Ref, Result, Schema, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const BYTES = 2 * 1024 * 1024;
const SECTION = /(?<head>^### Skill: (?<name>[^\n]+)\n(?:[^\n]+\n)*\n)(?<body>(?:(?!^### Skill: ).)*)/gmsv;
const BRACKETED = /(?:^|\n\n)\[[^\n]*\](?=\n|$)/gv;
const MISSING = /^(?<opening>\s*The text of these skills was cut short or left out to save room: )(?<names>.*?)(?<closing>\. .*)$/sv;
const ENCODER = new TextEncoder();

// --- [TYPES] ---------------------------------------------------------------------------

const Texts = Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, text: Schema.String }));

class SkillTexts extends Context.Service<SkillTexts>()('@rasm/dreamweave/hooks/skill-texts/SkillTexts', {
    make: Effect.gen(function* () {
        const [engine, store, shown] = yield* Effect.all([Engine, Store, Ref.make(HashSet.empty<string>())]);
        const key = `${engine.plugin.name}:skills`;
        const saved = store.get(key, Texts).pipe(
            Effect.tapError((error) => Effect.logWarning('skill texts unread', Cause.fail(error))),
            Effect.orElseSucceed(Option.none),
            Effect.map((stored) => Record.map(Record.fromIterableBy(Option.getOrElse(stored, Array.empty<(typeof Texts.Type)[number]>), Struct.get('name')), Struct.get('text'))),
        );
        return {
            save: (name: string, text: string) =>
                store
                    .update(key, Texts, (stored) => {
                        const others = Option.getOrElse(stored, Array.empty<(typeof Texts.Type)[number]>).filter((entry) => entry.name !== name);
                        const [, entriesWithinLimit] = Array.mapAccum([{ name, text }, ...others], 0, (used, entry) => {
                            const total = used + ENCODER.encode(entry.text).byteLength;
                            return total <= BYTES ? [total, [entry]] : [used, []];
                        });
                        return Option.some(entriesWithinLimit.flat());
                    })
                    .pipe(Effect.when(Effect.succeed(name !== '')), Effect.ignore({ log: 'Warn', message: 'skill text not stored' }), Effect.annotateLogs({ skill: name })),
            restore: Effect.fnUntraced(function* (attachment: string) {
                const [texts, before] = yield* Effect.all([saved, Ref.get(shown)]);
                const { opening = '', names = '', closing = '' } = MISSING.exec(attachment)?.groups ?? {};
                const absent = names.split(', ').filter((name) => name !== '' && !HashSet.has(before, name));
                const [omitted, unsaved] = Array.partition(absent, (name) =>
                    Result.map(
                        Result.fromNullishOr(texts[name], () => name),
                        (text) => `### Skill: ${name}\n\n${text}`,
                    ),
                );
                const note = [...omitted, ...(Array.isReadonlyArrayEmpty(unsaved) ? [] : [`${opening}${unsaved.join(', ')}${closing}`])].join('\n\n');
                const sections = Array.fromIterable(attachment.matchAll(SECTION)).map(({ groups: { head = '', name = '', body = '' } = {} }) => {
                    const full = texts[name]?.trimEnd() ?? '';
                    return { head, name, full, body: Option.getOrElse(complete(body, full), () => body) };
                });
                const [whole, cut] = Array.partition(sections, ({ name, body, full }) => (body.startsWith(full) ? Result.succeed(name) : Result.fail(name)));
                yield* Array.isReadonlyArrayEmpty(sections) ? Effect.void : Ref.set(shown, HashSet.fromIterable(whole));
                yield* Array.isReadonlyArrayEmpty(cut) ? Effect.void : Effect.logWarning('skills neither whole nor cut at a bracketed line').pipe(Effect.annotateLogs({ skills: cut.join(', ') }));
                const lead = Array.isReadonlyArrayEmpty(sections) ? attachment : attachment.slice(0, attachment.search(SECTION));
                return opening === '' ? [lead, ...sections.map(({ head, body }) => head + body)].join('') : Option.getOrNull(Option.liftPredicate(note, String.isNonEmpty));
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const complete = (body: string, full: string) =>
    Option.map(
        Array.findFirst(body.matchAll(BRACKETED), ({ 0: line, index }) => full.startsWith(body.slice(0, index)) && !full.startsWith(body.slice(0, index + line.length))),
        ({ 0: line, index }) => full + body.slice(index + line.length),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { SkillTexts };
