import { HostError } from '@rasm/object-model/host-object';
import { UxpHost } from '@rasm/uxp/plugin';
import type { Document, Page, PageItem, Spread } from 'adobe:indesign';
import { Effect, Match, Number } from 'effect';
import { InDesign } from '#/scripting/application';

// --- [TYPES] ---------------------------------------------------------------------------

type Exported = Document | Page | Spread | PageItem;

// --- [CONSTANTS] -----------------------------------------------------------------------

const POINTS_PER_INCH = 72;

// --- [OPERATIONS] ----------------------------------------------------------------------

const exportable =
    (host: InDesign['Service']) =>
    (value: unknown): value is Exported =>
        host.document(value) || (host.page(value) && host.spread(value.parent)) || host.spread(value) || host.item(value);
const exportPng = Effect.fn('exportPng')(function* (found: Exported, path: string) {
    const [host, { fs }] = yield* Effect.all([InDesign, UxpHost]);
    const { app, ExportFormat, PNGExportRangeEnum, PNGColorSpaceEnum, PNGQualityEnum } = host;
    const { source, range } = Match.value(found).pipe(
        Match.when(host.document, (each) => ({ source: each, range: { pageString: '+1', exportingSpread: true } })),
        Match.when(host.page, (each) => ({ source: each.parent.parent, range: { pageString: `+${each.documentOffset + 1}`, exportingSpread: false } })),
        Match.when(host.spread, (each) => ({ source: each.parent, range: { pageString: `+${each.pages.firstItem().documentOffset + 1}`, exportingSpread: true } })),
        Match.orElse((each) => ({ source: each, range: {} })),
    );
    const refused = HostError.refused(`PNG export of ${found.toSpecifier()}`);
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
        exportResolution: POINTS_PER_INCH,
        ...range,
    });
    yield* Effect.try({ try: () => source.exportFile(ExportFormat.PNG_FORMAT, path), catch: refused }).pipe(
        Effect.andThen(Effect.try({ try: () => fs.readFileSync(path).byteLength, catch: refused })),
        Effect.filterOrFail(Number.isGreaterThan(0), () => refused()),
    );
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { exportable, exportPng };
