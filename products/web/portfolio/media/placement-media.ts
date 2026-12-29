import { Rendition } from '@rasm/web-media/rendition';
import { Alt } from '@rasm/web-media/view/alt';
import { Picture } from '@rasm/web-media/view/picture';
import { Array, Effect, Match, Order, Schema, Stream, Struct } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { MediaStatus } from '#/media/status';
import { Asset } from '#/model/asset';
import { Placement } from '#/model/placement';

// --- [VALUES] --------------------------------------------------------------------------

const presentations = {
    expandable: { decorative: false, expands: true, priority: 'visible', still: false, whole: false },
    expanded: { decorative: false, expands: false, priority: 'visible', still: false, whole: true },
    full: { decorative: false, expands: false, priority: 'deferred', still: false, whole: false },
    preview: { decorative: false, expands: false, priority: 'deferred', still: true, whole: false },
    thumbnail: { decorative: true, expands: false, priority: 'deferred', still: true, whole: false },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Presentation = Schema.Literals(Struct.keys(presentations));

const PlacementMediaProps = Schema.Struct({ placement: Schema.toType(Placement), active: Schema.Boolean, priority: Schema.optionalKey(Schema.Boolean), presentation: Presentation });

const PlacementMediaMessage = UiSchema.TaggedEnum({ FailedLoad: {}, ClickedRetry: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const source =
    (asset: typeof Asset.Type, sheet?: number) =>
    ({ width, mime }: Pick<Rendition, 'width' | 'mime'>) => ({ width, mime, src: Asset.href(asset, width, sheet) });
const pictured = (image: typeof Asset.cases.image.Type, whole = false) => ({ image, src: Asset.href(image), sources: whole ? [] : (image.renditions ?? []).map(source(image)) });

const picturedSheet = (asset: typeof Asset.cases.pdf.Type, { number, width, height }: typeof Asset.Sheet.Type, renditions: NonNullable<(typeof Asset.Sheet.Type)['renditions']>) => {
    const [widest, ...narrower] = Array.sortWith(renditions, Struct.get('width'), Order.flip(Order.Number));
    return { image: { mime: widest.mime, width: widest.width, height: Math.ceil((widest.width * height) / width) }, src: Asset.href(asset, widest.width, number), sources: narrower.map(source(asset, number)) };
};

const LazyPdfSheet = Component.lazy('PdfSheet', () => import('#/media/pdf-sheet').then((module) => module.PdfSheet));

const PauseInactive = Mount.make('PauseInactive', { args: Struct.pick(PlacementMediaProps.fields, ['active']) }, (node: HTMLVideoElement, _, changes) =>
    changes.pipe(
        Stream.runForEach(({ active }) => (active ? Effect.void : Effect.sync(() => node.pause()))),
        Effect.as(Component.noop),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const PlacementMedia = Object.assign(
    Html.component({ name: 'PlacementMedia', props: PlacementMediaProps, model: Schema.Struct({ attempt: Schema.Int, failed: Schema.Boolean }), message: PlacementMediaMessage }).make({
        init: () => ({ attempt: 0, failed: false }),
        update: { FailedLoad: ($) => $.evolve({ failed: true }), ClickedRetry: ($) => $.evolve({ attempt: $.model.attempt + 1, failed: false }) },
        view: (h, model) => {
            const { placement, active, priority = false, presentation } = h.props;
            const settings = presentations[presentation];
            const label = settings.decorative ? '' : Placement.describe(placement);
            const alt = settings.decorative ? Alt.cases.Decorative.make({}) : Alt.cases.Described.make({ text: label });
            const load = active ? settings.priority : 'hidden';
            const picture = { alt, sizes: '100vw', priority: priority ? 'critical' : load } as const;
            return model.failed
                ? MediaStatus.failure(h, { asset: placement.asset, message: 'Video failed to play', onRetry: PlacementMediaMessage.ClickedRetry() })
                : Match.value(placement).pipe(
                      Match.discriminatorsExhaustive('kind')({
                          pdf: ({ asset, page }) =>
                              settings.whole || page.renditions === undefined
                                  ? LazyPdfSheet(h, {
                                        key: `${asset.id}-${page.number}-${settings.whole}-${model.attempt}`,
                                        props: { asset, page, expanded: settings.whole },
                                        fallback: (result) => (result._tag === 'Failure' ? MediaStatus.failure(h, { asset, message: 'PDF viewer failed to load', onRetry: PlacementMediaMessage.ClickedRetry(), attempt: model.attempt }) : MediaStatus.loading(h)),
                                    })
                                  : Picture(h, { key: `${asset.id}-${page.number}`, props: { ...picture, ...picturedSheet(asset, page, page.renditions) } }),
                          video: ({ poster, asset }) =>
                              settings.still && poster !== undefined
                                  ? Picture(h, { key: poster.id, props: { ...picture, ...pictured(poster), priority: 'deferred' } })
                                  : h.video
                                        .key(`${model.attempt}`)
                                        .attrs({
                                            ...(settings.decorative ? { 'aria-hidden': 'true' } : { 'aria-label': label }),
                                            controls: settings.still ? undefined : '',
                                            height: `${asset.height}`,
                                            playsinline: '',
                                            poster: poster && Asset.href(poster),
                                            preload: active || settings.still || priority || settings.expands ? 'metadata' : 'none',
                                            src: Asset.href(asset),
                                            width: `${asset.width}`,
                                        })
                                        .style({ backgroundImage: asset.placeholder && `url("${asset.placeholder.dataUrl()}")`, backgroundSize: 'cover' })
                                        .on('error', PlacementMediaMessage.FailedLoad())
                                        .onMount(PauseInactive({ active })),
                          image: ({ asset }) => {
                              const crop = Placement.crop(placement);
                              const focalPoint = crop && Rendition.FocalPoint.make({ x: crop.x / Placement.focalPointRange.maximum, y: crop.y / Placement.focalPointRange.maximum });
                              return Picture(h, { key: asset.id, props: { ...picture, ...pictured(asset, settings.whole), ...(focalPoint && { focalPoint }) } });
                          },
                      }),
                  );
        },
    }),
    { Presentation, presentations, fields: PlacementMediaProps.fields },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PlacementMedia };
