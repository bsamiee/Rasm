import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import { CharacterStyle } from '@rasm/typesetting/style/character';
import { ParagraphStyle } from '@rasm/typesetting/style/paragraph';
import type indesign from 'adobe:indesign';
import { Array, Data, Effect, Equal, flow, Option, Order, Predicate, Record, Result, Schema, Struct } from 'effect';
import { InDesign } from '#/application';
import { Fields } from '#/fields';
import { InDesignObject } from '#/object';
import { planKerning } from '#/plan-kerning';
import { TextSettings } from '#/text-settings';

// --- [VALUES] --------------------------------------------------------------------------

const GLYPHS = ['caps', 'position', 'transform', 'features'] as const satisfies readonly (keyof CharacterStyle)[];

// --- [TYPES] ---------------------------------------------------------------------------

const GrammarIssue = Schema.Struct({ startIndex: Schema.Int, foundText: Schema.String, suggestions: Schema.Array(Schema.String) });

class InDesignText extends Data.Class<{ readonly text: indesign.Text | indesign.TextDefault | indesign.ParagraphStyle }> {
    static readonly Change = Schema.Struct({ paragraph: Schema.optionalKey(ParagraphStyle.Partial.mapFields(Struct.pick(Struct.keys(TextSettings.fields.paragraph.fields)))), character: Schema.optionalKey(CharacterStyle.Partial.mapFields(Struct.pick(Struct.keys(TextSettings.fields.character.fields)))) });
    static readonly Adjustment = Schema.Struct({
        kerning: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to kerning of the gap after text, negative tightens' })),
        tracking: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to each style run, negative tightens' })),
        baselineShift: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em of point size added to each style run, up positive' })),
        marks: CharacterStyle.Partial.fields.marks,
    });
    static readonly Increments = Schema.Struct({ kerning: Schema.Finite, baselineShift: Schema.Finite });
    static readonly GrammarIssue = GrammarIssue;

    static readonly of = (object: unknown) =>
        Option.liftPredicate(InDesign.hasMember('texts')(object) && !InDesign.is.Text(object) ? object.texts.item(0) : object, Predicate.or(Predicate.or(InDesign.is.Text, InDesign.is.TextDefault), InDesign.is.ParagraphStyle)).pipe(
            Option.map((text) => new InDesignText({ text })),
            Effect.fromOption(() => SearchError.from({ _tag: 'Missing' }, 'text', { query: InDesign.is.Object(object) ? object.toSpecifier() : undefined })()),
        );
    static readonly selected = InDesign.selection.pipe(
        Effect.flatMap((objects) => lookup(objects, { subject: 'selection', names: (item) => [item.toSpecifier()] })),
        Effect.flatMap(InDesignText.of),
    );

    // --- [SETTINGS]

    settings() {
        return Effect.map(this.#readSettings(), Struct.get('settings'));
    }
    write({ paragraph = {}, character = {} }: typeof InDesignText.Change.Type) {
        const { text } = this;
        return Effect.flatMap(
            this.#readSettings(),
            Effect.fnUntraced(function* ({ context, stored, settings }) {
                const merged = yield* Effect.all({ paragraph: ParagraphStyle.make(settings.paragraph).merge(paragraph), character: CharacterStyle.make(settings.character).merge(character) });
                const glyphs = TextSettings.mergeGlyphs(settings.character, character, merged.character);
                const { equivalents, schema } = TextSettings.codecFor({ ...context, paragraphDirection: Option.getOrElse(merged.paragraph.direction, () => context.paragraphDirection) });
                const optional = Schema.Struct({ paragraph: schema.fields.paragraph.mapFields(Struct.map(Schema.optionalKey)), character: schema.fields.character.mapFields(Struct.map(Schema.optionalKey)), preferences: schema.fields.preferences.mapFields(Struct.map(Schema.optionalKey)) });
                const encoded = yield* Schema.encodeEffect(optional)({
                    paragraph: Struct.pick(merged.paragraph, [...Struct.keys(paragraph), ...('direction' in paragraph ? (['alignment'] as const) : [])]),
                    character: {
                        ...Struct.pick(merged.character, Struct.keys(Struct.omit(character, GLYPHS))),
                        ...(GLYPHS.some((field) => field in character) && { glyphs: { ...glyphs, features: { ...Record.fromIterableWith(stored.character.glyphs.opentypeFeatures ?? [], ([tag]) => [tag, 0]), ...glyphs.features } } }),
                    },
                    preferences: Record.filter(Struct.pick(merged.character, Struct.keys(schema.fields.preferences.fields)), (value, field) => !Equal.equals(value, settings.character[field])),
                });
                const current = flatten(stored);
                return yield* new InDesignObject({ object: text }).write(
                    Record.map(flatten(encoded), (member, name) => {
                        const storedMember = current[name];
                        return Predicate.isString(member) && Predicate.isString(storedMember) && Option.exists(Record.get(equivalents, name), (table) => Equal.equals(Record.get(table, member), Record.get(table, storedMember))) ? storedMember : member;
                    }),
                );
            }),
        );
    }
    change(change: typeof InDesignText.Change.Type) {
        const fields = Struct.keys(change).flatMap((group) => Struct.keys(change[group] ?? {}).map((field) => `${group} ${field}`));
        return Effect.andThen(InDesign.commit(`Set ${fields.join(', ')} of ${this.text.toSpecifier()}`, this.write(change)), this.settings());
    }

    // --- [ADJUSTMENTS]

    adjust(adjustment: typeof InDesignText.Adjustment.Type) {
        const { text } = this;
        const { kerning = 0, tracking = 0, baselineShift = 0, marks: { x = 0, y = 0 } = {} } = adjustment;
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
            const kerningWrites = yield* Effect.forEach(kerning === 0 ? [] : [text], (range) => (InDesign.is.Text(range) ? planKerning(range, encoded.kerning) : SearchError.from({ _tag: 'Missing' }, 'text range', { query: range.toSpecifier() })()));
            return yield* InDesign.commit(`Adjust ${Struct.keys(adjustment).join(', ')} of ${text.toSpecifier()}`, Effect.forEach([...runs, ...Array.flatten(kerningWrites)], ([object, values]) => new InDesignObject({ object }).write(values)).pipe(Effect.map(flow(Array.flatten, Array.dedupe))));
        });
    }
    increments() {
        const { text } = this;
        return InDesign.use(({ app: { textPreferences } }) =>
            Effect.try({ try: () => ({ kerning: textPreferences.kerningKeyIncrement, baselineShift: textPreferences.baselineShiftKeyIncrement / (InDesign.is.Text(text) ? text.textStyleRanges.firstItem() : text).pointSize }), catch: ObjectModelError.refused('keyboard increments') }),
        ).pipe(
            Effect.bind('em', ({ kerning }) => Effect.orDie(TextSettings.decodeIncrement(kerning))),
            Effect.map(({ em, baselineShift }) => InDesignText.Increments.make({ kerning: em, baselineShift })),
        );
    }

    // --- [GRAMMAR]

    grammar() {
        return Effect.map(this.#checkGrammar(), Struct.get('issues'));
    }
    correct(corrections: readonly (Pick<typeof GrammarIssue.Type, 'startIndex' | 'foundText'> & { readonly suggestion?: number | undefined })[]) {
        const lastFirst = Array.sort(
            corrections,
            Order.mapInput(Order.flip(Order.Number), ({ startIndex }: (typeof corrections)[number]) => startIndex),
        );
        const corrected = Effect.forEach(
            lastFirst,
            ({ startIndex, foundText, suggestion = 0 }) => {
                const refusal = ObjectModelError.refused(`grammar correction of ${foundText} at ${startIndex}`);
                return this.#checkGrammar().pipe(
                    Effect.filterOrFail(
                        ({ issues }) => issues.some((issue) => issue.startIndex === startIndex && issue.foundText === foundText),
                        ({ issues }) => SearchError.from({ _tag: 'Missing' }, 'grammar issue', { query: foundText, candidates: Array.map(issues, Struct.get('foundText')) })(),
                    ),
                    Effect.flatMap(({ range }) => Effect.try({ try: () => range.applyGrammarFix(startIndex, suggestion), catch: refusal })),
                    Effect.filterOrFail(
                        (applied) => applied === 1,
                        () => refusal(),
                    ),
                );
            },
            { discard: true },
        );
        return InDesign.commit(`Correct ${Array.map(corrections, Struct.get('foundText')).join(', ')}`, corrected);
    }

    #checkGrammar() {
        const { text } = this;
        const refusal = ObjectModelError.refused(`grammar of ${text.toSpecifier()}`);
        return Effect.gen(function* () {
            const { app } = yield* InDesign;
            const range = yield* Effect.fromOption(Option.liftPredicate(text, InDesign.is.Text), () => SearchError.from({ _tag: 'Missing' }, 'text range', { query: text.toSpecifier() })());
            const checked = yield* Predicate.hasProperty(range, 'checkGrammar') ? Effect.try({ try: () => range.checkGrammar(), catch: refusal }) : ObjectModelError.unavailable('grammar check, which InDesign has from version 22')();
            yield* Effect.try({ try: () => app.grammarCheckPreference, catch: ObjectModelError.unavailable('grammar check, which this InDesign installation leaves out') });
            const issues = yield* Effect.mapError(decodeGrammarIssues(checked), refusal);
            return { range, issues: issues.filter(({ startIndex }) => startIndex >= range.index && startIndex < range.index + range.length) };
        });
    }
    #readSettings() {
        const { text } = this;
        const view = new InDesignObject({ object: text });
        const page = Option.liftPredicate(text, InDesign.is.Text).pipe(
            Option.flatMap(({ parentTextFrames }) => Array.head(parentTextFrames)),
            Option.flatMapNullishOr((frame) => (InDesign.is.PageItem(frame) ? frame : frame.parent).parentPage),
        );
        return Effect.gen(function* () {
            const [{ app }, context] = yield* Effect.all([InDesign, view.read(TextSettings.AlignmentContext, () => ({ side: Effect.succeed(Option.map(page, Struct.get('side'))) }))]);
            const { schema } = TextSettings.codecFor(context);
            const owners = { paragraph: text, character: text, preferences: Option.getOrElse(view.document, () => app).textPreferences };
            const stored = yield* Fields.read(Schema.toEncoded(schema), `settings of ${text.toSpecifier()}`, () => Record.map(schema.fields, ({ fields }: { readonly fields: Record.ReadonlyRecord<string, Schema.Top> }, group) => Record.map(fields, () => owners[group])));
            const {
                paragraph,
                character: { glyphs, ...character },
                preferences,
            } = yield* Effect.orDie(Schema.decodeEffect(schema)(stored));
            return { context, stored, settings: TextSettings.make({ paragraph, character: { ...character, ...glyphs, ...preferences } }) };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGrammarIssues = Schema.decodeEffect(Schema.fromJsonString(Schema.Array(GrammarIssue)));
const flatten = (grouped: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, unknown>>>): Record.ReadonlyRecord<string, unknown> => Record.fromEntries(Record.values(grouped).flatMap(Record.values).flatMap(Record.toEntries));

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignText };
