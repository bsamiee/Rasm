import { ObjectModelError } from '@rasm/object-model/errors';
import type { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpHost } from '@rasm/uxp/host';
import type { Document, Page, PageItem, Spread } from 'adobe:indesign';
import { Effect, Match, Number, Option } from 'effect';
import { InDesign } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const render = Effect.fn('render')(function* (target: Specifier, path: string) {
    const [{ app, ExportFormat, PNGExportRangeEnum, PNGColorSpaceEnum, PNGQualityEnum }, { fs }] = yield* Effect.all([InDesign, UxpHost]);
    const found = yield* Effect.filterOrFail(
        InDesign.resolve(target),
        (value): value is Document | Page | Spread | PageItem => InDesign.document(value) || (InDesign.page(value) && InDesign.spread(value.parent)) || InDesign.spread(value) || InDesign.item(value),
        () => SearchError.of({ subject: 'document, document page, spread, or page item', query: Option.some(target.path) }),
    );
    const { source, range } = Match.value(found).pipe(
        Match.when(InDesign.document, (each) => ({ source: each, range: { pageString: '+1', exportingSpread: true } })),
        Match.when(InDesign.page, (each) => ({ source: each.parent.parent, range: { pageString: `+${each.documentOffset + 1}`, exportingSpread: false } })),
        Match.when(InDesign.spread, (each) => ({ source: each.parent, range: { pageString: `+${each.pages.firstItem().documentOffset + 1}`, exportingSpread: true } })),
        Match.orElse((each) => ({ source: each, range: {} })),
    );
    const refused = ObjectModelError.refused(`PNG export of ${found.toSpecifier()}`);
    yield* UxpHost.preserve(app.pngExportPreferences, {
        pngColorSpace: PNGColorSpaceEnum.RGB,
        pngQuality: PNGQualityEnum.MAXIMUM,
        transparentBackground: false,
        antiAlias: true,
        useDocumentBleeds: false,
        simulateOverprint: false,
        pngExportRange: PNGExportRangeEnum.EXPORT_RANGE,
        pngSuffix: '',
        exportingHiddenSpread: true,
        exportResolution: 72,
        ...range,
    });
    yield* Effect.try({ try: () => source.exportFile(ExportFormat.PNG_FORMAT, path), catch: refused }).pipe(
        Effect.andThen(Effect.try({ try: () => fs.readFileSync(path).byteLength, catch: refused })),
        Effect.filterOrFail(Number.isGreaterThan(0), () => refused()),
    );
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { render };
