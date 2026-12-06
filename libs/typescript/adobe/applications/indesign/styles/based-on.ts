import { HostError } from '@rasm/object-model/host-error';
import { Specifier } from '@rasm/object-model/specifier';
import type { Application, CellStyle, CharacterStyle, InDesignDOMObject, ObjectStyle, ParagraphStyle, TableStyle, Text } from 'adobe:indesign';
import { Array, Effect, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { InDesign } from '#/scripting/application';
import { encodeText, pick, properties } from '#/scripting/properties';
import { resolve } from '#/scripting/specifiers';
import { ParagraphStyle as ParagraphStyleRecord, Style } from '#/styles/records.shared';
import { TextSettings } from '#/text/settings';

// --- [OPERATIONS] ----------------------------------------------------------------------

const overrides = (text: Pick<Text, 'textHasOverrides' | 'toSpecifier'>) =>
    InDesign.use(({ StyleType }) => Effect.try({ try: () => ({ paragraph: text.textHasOverrides(StyleType.PARAGRAPH_STYLE_TYPE), character: text.textHasOverrides(StyleType.CHARACTER_STYLE_TYPE) }), catch: HostError.refused(`overrides of ${text.toSpecifier()}`) }));
const readDiffering = Effect.fnUntraced(function* (object: InDesignDOMObject<unknown>, held: Record.ReadonlyRecord<string, unknown>, base: Record.ReadonlyRecord<string, unknown>, except: Schema.Struct.Fields) {
    const { fields } = (yield* InDesign).declaration(object.constructorName);
    return Record.filter(held, (value, name) => Option.exists(Record.get(fields, name), Struct.get('settable')) && !Record.has(except, name) && encodeText(value) !== encodeText(base[name]));
});
const styleRecord = Effect.fnUntraced(function* (style: ParagraphStyle | CharacterStyle | ObjectStyle | TableStyle | CellStyle) {
    const host = yield* InDesign;
    const ancestors = host.ancestors(style.parent);
    const held = yield* properties(style);
    const { basedOn } = held;
    const container = Option.getOrElse(Array.findFirst(ancestors, host.document), (): Application => host.app);
    const [own, above] = yield* Effect.all([Schema.decodeEffect(Specifier.FromString)(style.toSpecifier()), Schema.decodeEffect(Specifier.FromString)(container.toSpecifier())]);
    const base: unknown = Predicate.isString(basedOn) ? yield* resolve(Specifier.make({ steps: [...above.steps, ...Array.map(Array.takeRight(own.steps, 1), ({ kind }) => ({ separator: '/' as const, kind, selector: Specifier.Selector.cases.Key.make({ key: 'name', value: basedOn }) }))] })) : basedOn;
    const baseProperties = host.domObject(base) ? yield* properties(base) : Record.empty<string, unknown>();
    const differing = yield* readDiffering(style, held, baseProperties, ParagraphStyleRecord.fields);
    const settings = yield* Option.liftPredicate(style, host.paragraphStyle).pipe(Option.map(TextSettings.read), Effect.transposeOption);
    return yield* pick(Style, style, () => ({
        group: Array.filterMap(ancestors, (ancestor) => (host.named(ancestor) && !host.document(ancestor) ? Result.succeed(ancestor.name) : Result.failVoid)),
        basedOn: host.ancestors(basedOn, 'basedOn'),
        differing,
        settings,
    }));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { overrides, readDiffering, styleRecord };
