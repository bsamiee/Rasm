import { HostError } from '@rasm/object-model/host-error';
import { Query } from '@rasm/search/query';
import type { FindChangeTextOption, FindTextPreference, Font } from 'adobe:indesign';
import { Array, Effect, Option, Predicate, Result, Struct } from 'effect';
import { InDesign } from '#/scripting/application';
import { pick, picked } from '#/scripting/properties';
import { search } from '#/search/find-change';
import { Font as FontRecord } from '#/text/records.shared';

// --- [OPERATIONS] ----------------------------------------------------------------------

const fontRecord = Effect.fnUntraced(function* (face: Font) {
    const host = yield* InDesign;
    const open = Option.toArray(yield* Effect.option(InDesign.current));
    const options = { includeFootnotes: true, includeHiddenLayers: true, includeLockedLayersForFind: true, includeLockedStoriesForFind: true, includeMasterPages: true } satisfies Partial<FindChangeTextOption>;
    const searched = yield* Effect.forEach(open, (document) => search({ mode: 'Text', find: Option.some({ appliedFont: face } satisfies Partial<FindTextPreference>), options: Option.some(options), change: Option.none() }, [document]));
    const styled = yield* Effect.try({
        try: () =>
            Array.flatMap(open, (document) => [...document.allParagraphStyles, ...document.allCharacterStyles])
                .filter(({ appliedFont, fontStyle }) => Predicate.isString(fontStyle) && Option.exists(Option.fromNullishOr(Predicate.isString(appliedFont) ? appliedFont : appliedFont?.fontFamily), (family) => Query.default.equivalence(`${family}\t${fontStyle}`, face.name)))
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { fontRecord };
