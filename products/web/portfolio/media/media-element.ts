import { Rendition } from '@rasm/web-media/rendition';
import { Effect, Match, Schema, Stream, Struct } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Labels } from '#/media/labels';
import { MediaStatus } from '#/media/status';
import { assetUrl } from '#/model/api';
import type { ImageAsset } from '#/model/asset';
import { Placement } from '#/model/placement';

// --- [MODELS] --------------------------------------------------------------------------

const Presentation = Schema.Literals(['expandable', 'expanded', 'full', 'preview', 'thumbnail']);

const MediaElementProps = Schema.Struct({
    placement: Schema.toType(Placement),
    active: Schema.Boolean,
    priority: Schema.Boolean,
    presentation: Presentation,
});

const MediaElementModel = Schema.Struct({
    attempt: Schema.Int,
    failed: Schema.Boolean,
});

const MediaElementMessage = UiSchema.TaggedEnum({
    FailedLoad: {},
    ClickedRetry: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const candidates = ({ id, width, renditions }: ImageAsset) => [...(renditions ?? []).map((rendition) => ({ width: rendition.width, src: assetUrl(id, rendition.width) })), { width, src: assetUrl(id) }];

const LazyPdfSheet = Component.lazy('PdfSheet', () => import('#/media/pdf-sheet').then((module) => module.PdfSheet));

const MountVideoPlayback = Mount.make('VideoPlayback', { args: Struct.pick(MediaElementProps.fields, ['active']) }, (node: HTMLVideoElement, initialArgs, changes) =>
    changes.pipe(
        Stream.prepend([initialArgs]),
        Stream.filter(({ active }) => !active),
        Stream.runForEach(() => Effect.sync(() => node.pause())),
        Effect.as(Component.noop),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const MediaElement = Object.assign(
    Html.component({
        name: 'MediaElement',
        props: MediaElementProps,
        model: MediaElementModel,
        message: MediaElementMessage,
    }).make({
        init: () => ({ attempt: 0, failed: false }),
        update: {
            FailedLoad: ($) => $.evolve({ failed: true }),
            ClickedRetry: ($) => $.evolve({ attempt: $.model.attempt + 1, failed: false }),
        },
        view: (h, model) => {
            const { placement, active, priority, presentation } = h.props;
            const url = assetUrl(placement.asset.id);
            const decorative = presentation === 'thumbnail';
            const label = decorative ? '' : Labels.placementAlt(placement);
            const thumbnail = presentation === 'preview' || presentation === 'thumbnail';
            const expanded = presentation === 'expanded';
            const eager = priority || presentation === 'expandable';
            return model.failed
                ? MediaStatus.failure(h, { asset: placement.asset, message: placement.kind === 'video' ? 'Video failed to play' : 'Image failed to load', onRetry: MediaElementMessage.ClickedRetry() })
                : Match.value(placement).pipe(
                      Match.discriminatorsExhaustive('kind')({
                          pdf: ({ asset, page }) =>
                              LazyPdfSheet(h, {
                                  key: `pdf-${asset.id}-${page.number}-${expanded}`,
                                  props: { asset, page, expanded },
                                  fallback: (result) => (result._tag === 'Failure' ? MediaStatus.failure(h, { asset, message: 'PDF viewer failed to load' }) : MediaStatus.loading(h)),
                              }),
                          video: ({ poster, asset: { width, height } }) =>
                              thumbnail && poster !== undefined
                                  ? h.img.attrs({
                                        alt: label,
                                        decoding: 'async',
                                        height: `${height}`,
                                        loading: 'lazy',
                                        sizes: 'auto, 100vw',
                                        src: assetUrl(poster.id),
                                        srcset: Rendition.srcset(candidates(poster), Struct.get('src')),
                                        width: `${width}`,
                                    })
                                  : h.video
                                        .key(`video-${model.attempt}`)
                                        .attrs({
                                            ...(decorative ? { 'aria-hidden': 'true' } : { 'aria-label': label }),
                                            controls: thumbnail ? undefined : '',
                                            height: `${height}`,
                                            playsinline: '',
                                            poster: poster === undefined ? undefined : assetUrl(poster.id),
                                            preload: active || thumbnail || eager ? 'metadata' : 'none',
                                            src: url,
                                            width: `${width}`,
                                        })
                                        .on('error', MediaElementMessage.FailedLoad())
                                        .onMount(MountVideoPlayback({ active })),
                          image: (image) =>
                              h.img
                                  .key(`image-${model.attempt}`)
                                  .attrs({
                                      alt: label,
                                      decoding: 'async',
                                      fetchpriority: Match.value({ priority, active }).pipe(
                                          Match.when({ priority: true }, () => 'high'),
                                          Match.when({ active: true }, () => 'auto'),
                                          Match.orElse(() => 'low'),
                                      ),
                                      height: `${image.asset.height}`,
                                      loading: expanded || eager ? 'eager' : 'lazy',
                                      sizes: eager ? '100vw' : 'auto, 100vw',
                                      src: url,
                                      srcset: expanded ? undefined : Rendition.srcset(candidates(image.asset), Struct.get('src')),
                                      width: `${image.asset.width}`,
                                  })
                                  .on('error', MediaElementMessage.FailedLoad()),
                      }),
                  );
        },
    }),
    { Presentation },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaElement };
