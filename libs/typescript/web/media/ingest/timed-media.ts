import { Array, Duration, Effect, HashMap, Number, Option, Predicate, Record, Stream, String } from 'effect';
import { ALL_FORMATS, AudioSampleSink, BlobSource, CanvasSink, Input, type InputTrack } from 'mediabunny';
import { WebMediaError } from '#/errors';
import { DecodedImage } from '#/ingest/decoded-image';
import { WebMediaMetadata } from '#/metadata';

// --- [VALUES] --------------------------------------------------------------------------

const LOUDEST = 2 ** (8 * Uint8Array.BYTES_PER_ELEMENT) - 1;

// --- [OPERATIONS] ----------------------------------------------------------------------

const openTrack = Effect.fnUntraced(function* <T extends InputTrack>(file: File, primary: (input: Input) => Promise<T | null>) {
    const unreadable = WebMediaError.from({ _tag: 'Unreadable' }, file.name);
    const read = <A>(step: () => Promise<A>) => Effect.tryPromise({ try: step, catch: unreadable });
    const input = yield* Effect.acquireDisposable(Effect.sync(() => new Input({ source: new BlobSource(file), formats: ALL_FORMATS })));
    const track = yield* Effect.filterOrFail(
        read(() => primary(input)),
        Predicate.isNotNull,
        () => unreadable(),
    );
    const { start, tags, ...fields } = yield* Effect.all(
        {
            start: read(() => track.getFirstTimestamp()),
            tags: read(() => input.getMetadataTags()),
            type: read(() => input.getMimeType()),
            duration: Effect.map(
                read(() => input.computeDuration()),
                Duration.seconds,
            ),
        },
        { concurrency: 'unbounded' },
    );
    const { title, description, album, artist, images = [] } = tags;
    const descriptions = Record.getSomes(Record.map({ title, description, album, creator: artist }, (text) => Option.filter(Option.fromUndefinedOr(text), String.isNonEmpty)));
    return { input, track, start, images, read, unreadable, fields: { ...fields, ...(!Record.isEmptyReadonlyRecord(descriptions) && { metadata: WebMediaMetadata.make(descriptions) }) } };
});

const timedMedia = {
    video: Effect.fnUntraced(function* (file: File, { poster }: { readonly poster: Option.Option<number> }) {
        const { input, track, start, fields, read, unreadable } = yield* openTrack(file, (opened) => opened.getPrimaryVideoTrack());
        const { rate, colorSpace, ...trackFields } = yield* Effect.all(
            {
                width: read(() => track.getDisplayWidth()),
                height: read(() => track.getDisplayHeight()),
                colorSpace: read(() => track.getColorSpace()),
                hasAudio: Effect.map(
                    read(() => input.getPrimaryAudioTrack()),
                    Predicate.isNotNull,
                ),
                rate: read(() => track.computeFrameRateMetrics()),
            },
            { concurrency: 'unbounded' },
        );
        const readFrame = Effect.fnUntraced(function* (fraction: number) {
            const sink = new CanvasSink(track, { alpha: yield* read(() => track.canBeTransparent()) });
            const { canvas } = yield* Effect.filterOrFail(
                read(() => sink.getCanvas(start + fraction * (Duration.toSeconds(fields.duration) - start))),
                Predicate.isNotNull,
                () => unreadable(),
            );
            return yield* DecodedImage.decode(canvas, file.name);
        });
        const still = (yield* read(() => track.canDecode())) ? yield* Effect.transposeOption(Option.map(poster, readFrame)) : Option.none();
        return { fields: { ...fields, ...trackFields, ...(rate.underlyingFrameRate !== null && { frameRate: rate.underlyingFrameRate }) }, colorSpace, still };
    }),
    audio: Effect.fnUntraced(function* (file: File, { peakCount }: { readonly peakCount: number }) {
        const { track, start, images, fields, read, unreadable } = yield* openTrack(file, (input) => input.getPrimaryAudioTrack());
        const seconds = Duration.toSeconds(fields.duration) - start;
        const peaks = yield* Stream.fromAsyncIterable(new AudioSampleSink(track).samples(), unreadable).pipe(
            Stream.map((decoded) => {
                using sample = decoded;
                const channels = sample.numberOfChannels;
                const data = new Float32Array(sample.allocationSize({ planeIndex: 0, format: 'f32' }) / Float32Array.BYTES_PER_ELEMENT);
                sample.copyTo(data, { planeIndex: 0, format: 'f32' });
                const peakAt = (frame: number) => Number.clamp(Math.floor(((sample.timestamp - start + frame / sample.sampleRate) / seconds) * peakCount), { minimum: 0, maximum: peakCount - 1 });
                const frameAt = (peak: number) => Math.ceil(((peak * seconds) / peakCount + start - sample.timestamp) * sample.sampleRate);
                return Array.range(peakAt(0), peakAt(sample.numberOfFrames - 1)).map((peak) => [peak, data.subarray(Number.max(0, frameAt(peak)) * channels, Number.min(sample.numberOfFrames, frameAt(peak + 1)) * channels).reduce((level, value) => Number.max(level, Math.abs(value)), 0)] as const);
            }),
            Stream.flattenIterable,
            Stream.runFold(HashMap.empty<number, number>, (levels, [peak, level]) =>
                HashMap.modifyAt(levels, peak, (loudestYet) =>
                    Option.some(
                        Number.max(
                            level,
                            Option.getOrElse(loudestYet, () => 0),
                        ),
                    ),
                ),
            ),
            Effect.map((levels) => {
                const loudest = Number.ReducerMax.combineAll(HashMap.values(levels));
                return Uint8Array.from({ length: peakCount }, (_, peak) => Math.round(Option.getOrElse(Option.flatMap(HashMap.get(levels, peak), Number.divide(loudest)), () => 0) * LOUDEST));
            }),
            Effect.when(read(() => track.canDecode())),
        );
        const cover = images.find(({ kind }) => kind === 'coverFront') ?? images[0];
        const still = yield* cover === undefined ? Effect.succeedNone : Effect.option(DecodedImage.decode(new Blob([new Uint8Array(cover.data)], { type: cover.mimeType }), file.name));
        return { fields: { ...fields, peaks: Option.getOrElse(peaks, () => new Uint8Array()) }, still };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { timedMedia };
