import { MediaAsset } from '@rasm/web-media/asset';
import { WebMediaError } from '@rasm/web-media/errors';
import { MediaConversion } from '@rasm/web-media/ingest/media-conversion';
import { IngestWorker } from '@rasm/web-media/ingest/worker';
import { Ladder } from '@rasm/web-media/ladder';
import type { Rendition } from '@rasm/web-media/rendition';
import { Array, ByteSize, Effect, Match, Schema, Stream, Struct } from 'effect';
import { EditorState } from '#/editor/state';
import { Asset } from '#/model/asset';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { Converting, Inspected, Reading } = EditorState.Inspection.cases;
const { mime } = Asset.cases.image.fields.renditions.schema.value.fields;
const isPdf = Schema.is(Asset.cases.pdf.fields.mime);
const decodeAsset = Schema.decodeUnknownEffect(Asset);
const encodeMedia = Schema.encodeEffect(MediaAsset);

const inspectFile = (source: File, id: typeof Asset.Id.Type) => {
    const describe = (pictures: readonly { readonly rendition: Pick<Rendition, 'width' | 'mime'>; readonly blob: Blob }[], sheet?: number) => ({
        renditions: pictures.map(({ rendition, blob }) => ({ width: rendition.width, size: blob.size, mime: rendition.mime })),
        files: pictures.map(({ rendition, blob }) => [Asset.href({ id }, rendition.width, sheet), blob] as const),
    });
    const inspected = (original: File, media: object, files: ReturnType<typeof describe>['files']) => Effect.map(decodeAsset({ ...media, id, name: original.name, size: original.size }), (asset) => Inspected.make({ asset, files: new Map([...files, [Asset.href(asset), original] as const]) }));
    const inspectPdf = (file: File) =>
        Effect.tryPromise({ try: () => import('@rasm/web-media/view/pdf/pdfjs'), catch: WebMediaError.from({ _tag: 'Unavailable' }, file.name) }).pipe(
            Effect.flatMap(({ Pdfjs }) =>
                Effect.map(Pdfjs.readPages(file, { concurrency: 8 }), (pages) =>
                    Pdfjs.drawPages(file, { size: 1600, ladder: Ladder.make({ widths: { _tag: 'Bytes', minimumWidth: 480, minimumStep: ByteSize.kilobytes(20), maximumCount: 2 }, formats: [{ mime: 'image/jpeg', quality: 0.8 }] }), concurrency: 2 }).pipe(
                        Stream.scan(Array.empty<ReturnType<typeof describe>>, (sheets, pictures) => Array.append(sheets, describe(pictures, sheets.length + 1))),
                        Stream.mapEffect((sheets) =>
                            Match.value(sheets.length).pipe(
                                Match.when(pages.length, () => inspected(file, { kind: 'pdf', mime: file.type, pages: Array.zipWith(pages, sheets, (page, { renditions }) => ({ ...page, renditions })) }, sheets.flatMap(Struct.get('files')))),
                                Match.orElse(() => Effect.succeed(Converting.make({ progress: sheets.length / pages.length }))),
                            ),
                        ),
                    ),
                ),
            ),
            Stream.unwrap,
        );
    const inspectMedia = (file: File) =>
        IngestWorker.use(({ ingest }) => ingest(file, { ladder: Ladder.make({ widths: { _tag: 'Bytes', minimumWidth: 256, minimumStep: ByteSize.kilobytes(20), maximumCount: 5 }, formats: [{ mime: Schema.is(mime)(file.type) ? file.type : Array.lastNonEmpty(mime.literals) }] }), concurrency: 8 })).pipe(
            Effect.filterOrFail(
                ({ asset }) => !MediaAsset.guards.video(asset) || document.createElement('video').canPlayType(asset.type) !== '',
                () => WebMediaError.of({ _tag: 'Unreadable' }, file.name),
            ),
            Effect.flatMap(({ asset, encoded, file: original }) => {
                const { renditions, files } = describe(encoded);
                return Effect.flatMap(encodeMedia(asset), (media) => inspected(original, { ...(media.kind === 'image' ? Struct.omit(media, ['renditions']) : media), ...(Array.isReadonlyArrayNonEmpty(renditions) && { renditions }) }, files));
            }),
            Stream.fromEffect,
        );
    const storable = Schema.is(Asset.ConvertedType)(source.type)
        ? Stream.unwrap(IngestWorker.useSync(({ convert }) => Stream.takeUntil(convert(source, MediaConversion.make({ target: MediaConversion.fields.target.cases.File.make({ mime: 'video/mp4' }) })), MediaConversion.Event.guards.Written)))
        : Stream.make(MediaConversion.Event.cases.Written.make({ file: source, isRoot: true }));
    return storable.pipe(
        Stream.flatMap(
            MediaConversion.Event.match({
                Progressed: ({ progress }) => Stream.make(Converting.make({ progress })),
                Written: ({ file }) =>
                    Stream.concat(
                        Stream.make(Reading.make({})),
                        Match.value(file).pipe(
                            Match.when(({ type }: File) => isPdf(type), inspectPdf),
                            Match.orElse(inspectMedia),
                        ),
                    ),
            }),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspectFile };
