import { Inspection } from '@rasm/media/inspection';
import { Effect, Match, Schema, Stream } from 'effect';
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

const VideoMountArgs = Schema.Struct({
    active: Schema.Boolean,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const LazyPdfSheet = Component.lazy('PdfSheet', () => import('#/media/pdf-sheet').then((module) => module.PdfSheet));

const pauseWhenInactive =
    (node: HTMLVideoElement) =>
    ({ active }: { readonly active: boolean }) =>
        Effect.sync(() => {
            if (!active) {
                node.pause();
            }
        });

const MountVideoPlayback = Mount.make('VideoPlayback', { args: VideoMountArgs }, (node: HTMLVideoElement, initialArgs, changes) =>
    Effect.gen(function* () {
        if (!initialArgs.active) {
            node.pause();
        }
        yield* Stream.runForEach(changes, pauseWhenInactive(node));
        return Component.noop;
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const MediaElement = Html.component({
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
        if (model.failed) {
            return MediaStatus.failure(h, {
                asset: placement.asset,
                message: placement.kind === 'video' ? 'Video failed to play' : 'Image failed to load',
                onRetry: MediaElementMessage.ClickedRetry(),
            });
        }
        if (placement.kind === 'video' && thumbnail && placement.poster !== undefined) {
            const poster: ImageAsset = placement.poster;
            return h.img.attrs({
                alt: label,
                decoding: 'async',
                height: `${placement.asset.height}`,
                loading: 'lazy',
                sizes: 'auto, 100vw',
                src: assetUrl(poster.id),
                srcset: Inspection.sourceSet(poster, (rendition) => assetUrl(poster.id, rendition)),
                width: `${placement.asset.width}`,
            });
        }
        return Match.value(placement).pipe(
            Match.discriminatorsExhaustive('kind')({
                pdf: ({ asset, page }) =>
                    LazyPdfSheet(h, {
                        key: `pdf-${asset.id}-${page.number}-${expanded}`,
                        props: { asset, page, expanded },
                        fallback: (result) => (result._tag === 'Failure' ? MediaStatus.failure(h, { asset, message: 'PDF viewer failed to load' }) : MediaStatus.loading(h)),
                    }),
                video: ({ poster, asset: { width, height } }) =>
                    h.video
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
                            srcset: expanded ? undefined : Inspection.sourceSet(image.asset, (rendition) => assetUrl(image.asset.id, rendition)),
                            width: `${image.asset.width}`,
                        })
                        .on('error', MediaElementMessage.FailedLoad()),
            }),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaElement };
