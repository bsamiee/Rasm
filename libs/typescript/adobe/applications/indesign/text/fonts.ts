import { HostError } from '@rasm/object-model/host-object';
import { Query } from '@rasm/search/query';
import { Unmatched } from '@rasm/search/unmatched';
import { UxpHost } from '@rasm/uxp/plugin';
import type { Document, FindChangeTextOption, FindTextPreference, Font } from 'adobe:indesign';
import { Array, Effect, Equal, Equivalence, Function, Number, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { InDesign } from '#/scripting/application';
import { pick, picked } from '#/scripting/properties';
import { search } from '#/search/find-change';
import { Font as FontRecord } from '#/text/records.shared';

// --- [OPERATIONS] ----------------------------------------------------------------------

const fonts = InDesign.use(({ app, FontStatus }) => {
    const listMissing = (open: Document) => {
        const used = open.fonts.everyItem();
        return Array.filterMap(Array.zip(used.name, used.status), ([label, status], index) => (FontStatus.INSTALLED.equals(status) ? Result.failVoid : Result.succeed({ names: Array.of(label), font: (): Font => open.fonts.item(index) })));
    };
    return Effect.try({
        try: () => {
            const every = app.fonts.everyItem();
            const faces = Array.map(Array.zip(Array.zip(every.name, every.postscriptName), Array.zip(every.fullName, Array.zip(every.fontFamily, every.fontStyleName))), ([[label, postscript], [full, [family, style]]], index) => ({ label, postscript, full, family, style, index }));
            const regular = Record.map(Array.groupBy(faces, Struct.get('family')), (listed) => Array.findFirst(listed, Predicate.Struct({ style: Equal.equals('Regular') })).pipe(Option.getOrElse(Function.constant(Array.headNonEmpty(listed)))).index);
            const installed = Array.map(Array.dedupeWith(faces, Equivalence.mapInput(Equivalence.String, Struct.get('postscript'))), ({ label, postscript, full, family, index }) => ({
                names: Array.make(label, postscript, full, ...(Option.contains(Record.get(regular, family), index) ? [family] : [])),
                font: (): Font => app.fonts.item(index),
            }));
            const candidates = [...installed, ...Array.flatMap(app.documents.everyItem().getElements(), listMissing)];
            return (name: string): Effect.Effect<Font, Unmatched> => Effect.map(Unmatched.single(candidates, 'font', Option.some(name), Struct.get('names')), ({ font }) => font());
        },
        catch: HostError.refused('fonts'),
    });
});
const findFont = (name: string) => Effect.flatMap(fonts, (lookup) => lookup(name));
const fontRecord = Effect.fnUntraced(function* (face: Font) {
    const host = yield* InDesign;
    const open = Option.toArray(yield* Effect.option(InDesign.current));
    const options = { includeFootnotes: true, includeHiddenLayers: true, includeLockedLayersForFind: true, includeLockedStoriesForFind: true, includeMasterPages: true } satisfies Partial<FindChangeTextOption>;
    const searched = yield* Effect.forEach(open, (document) => search({ mode: 'Text', find: Option.some({ appliedFont: face } satisfies Partial<FindTextPreference>), options: Option.some(options), change: Option.none() }, [document]));
    const styled = yield* Effect.try({
        try: () =>
            Array.flatMap(open, (document) => [...document.allParagraphStyles, ...document.allCharacterStyles])
                .filter(({ appliedFont, fontStyle }) => Predicate.isString(fontStyle) && Option.exists(Option.fromNullishOr(Predicate.isString(appliedFont) ? appliedFont : appliedFont?.fontFamily), (family) => Query.Equivalence(`${family}\t${fontStyle}`, face.name)))
                .map((each) => each.toSpecifier()),
        catch: HostError.refused(`uses of ${face.name}`),
    });
    const installed = yield* Effect.try({
        try: () => {
            const every = host.app.fonts.everyItem();
            return {
                ...picked(FontRecord.fields.installed, face, ['styles', 'axes', 'features']),
                styles: Array.dedupe(Array.filterMap(Array.zip(every.fontFamily, every.fontStyleName), ([family, named]) => (family === face.fontFamily ? Result.succeed(named) : Result.failVoid))),
                axes: Option.liftThrowable(() => Array.zip(face.designAxesName, face.designAxesValues).map(([name, value]) => ({ name, value })))(),
                features: Array.filterMap(host.members('OpenTypeFeature'), (feature) => (face.checkOpenTypeFeature(feature) ? Result.succeed(feature.toString()) : Result.failVoid)),
            };
        },
        catch: HostError.refused(`styles and features of ${face.name}`),
    }).pipe(Effect.when(Effect.sync(() => face.status.equals(host.FontStatus.INSTALLED))));
    return yield* pick(FontRecord, face, () => ({ uses: [...Array.flatMap(searched, ({ matches }) => Array.map(matches, Struct.get('specifier'))), ...styled], installed }));
});
const fontFile = Effect.fn('fontFile')(function* (face: Font, text: string, file: string) {
    const [host, { fs }] = yield* Effect.all([InDesign, UxpHost]);
    const refused = HostError.refused(`subset of ${face.name}`);
    const subset = Effect.try({ try: () => face.createSubsetFont(text, file), catch: refused }).pipe(
        Effect.andThen(Effect.try({ try: () => fs.readFileSync(file).byteLength, catch: refused })),
        Effect.filterOrFail(Number.isGreaterThan(0), () => refused()),
        Effect.as(Option.some({ file, postscriptName: Option.none<string>() })),
    );
    return face.status.equals(host.FontStatus.INSTALLED)
        ? yield* Effect.try({ try: () => fs.lstatSync(face.location), catch: HostError.refused(face.location) }).pipe(
              Effect.as(Option.some({ file: face.location, postscriptName: Option.some(face.postscriptName) })),
              Effect.catchIf((error) => Schema.is(UxpHost.Missing)(error.cause), Function.constant(subset)),
          )
        : Option.none();
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { findFont, fontFile, fontRecord };
