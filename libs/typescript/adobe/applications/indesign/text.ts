import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import type indesign from 'adobe:indesign';
import { Array, Data, Effect, Equal, flow, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { InDesign } from '#/application';
import { Fields } from '#/fields';
import { kern } from '#/kerning';
import { InDesignObject } from '#/object';
import { TextSettings } from '#/text-settings';

// --- [TYPES] ---------------------------------------------------------------------------

class InDesignText extends Data.Class<{ readonly text: indesign.Text | indesign.TextDefault | indesign.ParagraphStyle }> {
    static readonly of = (found: unknown) =>
        Option.liftPredicate(InDesign.is.TextContainer(found) && !InDesign.is.Text(found) ? found.texts.item(0) : found, Predicate.or(Predicate.or(InDesign.is.Text, InDesign.is.TextDefault), InDesign.is.ParagraphStyle)).pipe(
            Option.map((text) => new InDesignText({ text })),
            Effect.fromOption(() => SearchError.from({ _tag: 'Missing' }, 'text', { query: InDesign.is.Object(found) ? found.toSpecifier() : undefined })()),
        );
    static readonly selected = InDesign.selection.pipe(
        Effect.flatMap((selected) => lookup(selected, { subject: 'selection', names: (item) => [item.toSpecifier()] })),
        Effect.flatMap(InDesignText.of),
    );

    settings() {
        return Effect.map(this.#held(), Struct.get('settings'));
    }
    change(change: { readonly paragraph?: Pick<typeof ParagraphStyle.Partial.Type, keyof TextSettings['paragraph']>; readonly character?: Pick<typeof CharacterStyle.Partial.Type, keyof TextSettings['character']> }) {
        const { paragraph = {}, character = {} } = change;
        const { text } = this;
        const fields = Struct.keys(change).flatMap((group) => Struct.keys(change[group] ?? {}).map((field) => `${group} ${field}`));
        const written = Effect.flatMap(
            this.#held(),
            Effect.fnUntraced(function* ({ placed, held, settings }) {
                const merged = yield* Effect.all({ paragraph: ParagraphStyle.make(settings.paragraph).merge(paragraph), character: CharacterStyle.make(settings.character).merge(character) });
                const { meanings, schema } = TextSettings.codec({ ...placed, paragraphDirection: Option.getOrElse(merged.paragraph.direction, () => placed.paragraphDirection) });
                const optional = Schema.Struct({ paragraph: schema.fields.paragraph.mapFields(Struct.map(Schema.optionalKey)), character: schema.fields.character.mapFields(Struct.map(Schema.optionalKey)), preferences: schema.fields.preferences.mapFields(Struct.map(Schema.optionalKey)) });
                const encoded = yield* Schema.encodeEffect(optional)({
                    paragraph: Struct.pick(merged.paragraph, [...Struct.keys(paragraph), ...('direction' in paragraph ? (['alignment'] as const) : [])]),
                    character: Struct.pick({ ...merged.character, glyphs: { ...Struct.pick(merged.character, ['position', 'transform']), features: { ...Record.fromIterableWith(held.character.glyphs.opentypeFeatures ?? [], ([tag]) => [tag, 0]), ...merged.character.features } } }, [
                        ...Struct.keys(Struct.omit(character, glyphs)),
                        ...(glyphs.some((field) => field in character) ? (['glyphs'] as const) : []),
                    ]),
                    preferences: Record.filter(Struct.pick(merged.character, Struct.keys(schema.fields.preferences.fields)), (value, field) => !Equal.equals(value, settings.character[field])),
                });
                const current = flatten(held);
                return yield* new InDesignObject({ object: text }).write(
                    Record.map(flatten(encoded), (member, name) => {
                        const kept = current[name];
                        return Predicate.isString(member) && Predicate.isString(kept) && Option.exists(Record.get(meanings, name), (table) => Equal.equals(Record.get(table, member), Record.get(table, kept))) ? kept : member;
                    }),
                );
            }),
        );
        return Effect.andThen(InDesign.commit(`Set ${fields.join(', ')} of ${text.toSpecifier()}`, written), this.settings());
    }
    adjust(deltas: { readonly kerning?: number; readonly tracking?: number; readonly baselineShift?: number; readonly marks?: Partial<Record<'x' | 'y', number>> }) {
        const { text } = this;
        const { kerning = 0, tracking = 0, baselineShift = 0, marks: { x = 0, y = 0 } = {} } = deltas;
        return Effect.gen(function* () {
            const encoded = yield* Effect.orDie(TextSettings.encodeDeltas({ kerning, tracking, baselineShift, marks: { x, y } }));
            const runs = yield* Effect.try({
                try: () =>
                    Array.map(
                        InDesign.is.Text(text) ? text.textStyleRanges.everyItem().getElements() : [text],
                        (run: indesign.TextStyleRange | indesign.TextDefault | indesign.ParagraphStyle) =>
                            [run, Record.filterMap({ tracking: encoded.tracking, baselineShift: encoded.baselineShift * run.pointSize, ...encoded.marks }, (amount, member) => (amount === 0 ? Result.failVoid : Result.succeed(run[member] + amount)))] as const,
                    ),
                catch: ObjectModelError.refused(`style runs of ${text.toSpecifier()}`),
            });
            const kerned = yield* Effect.forEach(kerning === 0 ? [] : [text], (range) => (InDesign.is.Text(range) ? kern(range, encoded.kerning) : SearchError.from({ _tag: 'Missing' }, 'text range', { query: range.toSpecifier() })()));
            return yield* InDesign.commit(`Adjust ${Struct.keys(deltas).join(', ')} of ${text.toSpecifier()}`, Effect.forEach([...runs, ...Array.flatten(kerned)], ([object, values]) => new InDesignObject({ object }).write(values)).pipe(Effect.map(flow(Array.flatten, Array.dedupe))));
        });
    }
    increments() {
        const { text } = this;
        return InDesign.use(({ app: { textPreferences } }) =>
            Effect.try({ try: () => ({ kerning: textPreferences.kerningKeyIncrement, baselineShift: textPreferences.baselineShiftKeyIncrement / (InDesign.is.Text(text) ? text.textStyleRanges.firstItem() : text).pointSize }), catch: ObjectModelError.refused('keyboard increments') }),
        ).pipe(
            Effect.bind('em', ({ kerning }) => Effect.orDie(TextSettings.decodeIncrement(kerning))),
            Effect.map(({ em, baselineShift }) => ({ kerning: em, baselineShift })),
        );
    }

    #held() {
        const { text } = this;
        const view = new InDesignObject({ object: text });
        const page = Option.liftPredicate(text, InDesign.is.Text).pipe(
            Option.flatMap(({ parentTextFrames }) => Array.head(parentTextFrames)),
            Option.flatMapNullishOr((holder) => (InDesign.is.PageItem(holder) ? holder : holder.parent).parentPage),
        );
        return Effect.gen(function* () {
            const [{ app }, placed] = yield* Effect.all([InDesign, view.read(TextSettings.Placement, () => Record.getSomes({ side: Option.map(page, Struct.get('side')) }))]);
            const { schema } = TextSettings.codec(placed);
            const holders = { paragraph: text, character: text, preferences: Option.getOrElse(view.document, () => app).textPreferences };
            const held = yield* Fields.read(Schema.toEncoded(schema), `settings of ${text.toSpecifier()}`, () => Record.map(schema.fields, ({ fields }: { readonly fields: Record.ReadonlyRecord<string, Schema.Top> }, group) => Record.map(fields, (row) => Fields.pick(row, holders[group]))));
            const {
                paragraph,
                character: { glyphs: drawn, ...character },
                preferences,
            } = yield* Effect.orDie(Schema.decodeEffect(schema)(held));
            return { placed, held, settings: TextSettings.make({ paragraph, character: { ...character, ...drawn, ...preferences } }) };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const glyphs = Struct.keys(TextSettings.Glyphs.fields);
const flatten = (grouped: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, unknown>>>): Record.ReadonlyRecord<string, unknown> => Record.fromEntries(Record.values(grouped).flatMap(Record.values).flatMap(Record.toEntries));

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignText };
