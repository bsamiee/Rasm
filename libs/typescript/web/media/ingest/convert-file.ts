import { Array, Duration, Effect, Option, Queue, Record, Stream, Struct } from 'effect';
import {
    AdtsOutputFormat,
    ALL_FORMATS,
    BlobSource,
    BufferTarget,
    CmafOutputFormat,
    canEncodeAudio,
    FlacOutputFormat,
    HlsOutputFormat,
    Input,
    Conversion,
    MovOutputFormat,
    Mp3OutputFormat,
    Mp4OutputFormat,
    OggOutputFormat,
    Output,
    type OutputFormat,
    PathedTarget,
    Quality,
    WavOutputFormat,
    WebMOutputFormat,
} from 'mediabunny';
import { WebMediaError } from '#/errors';
import { MediaConversion } from '#/ingest/media-conversion';

// --- [OPERATIONS] ----------------------------------------------------------------------

const withEncoder = <Format extends OutputFormat>(format: Format, subject: string, register: () => Promise<unknown>) => Effect.as(Effect.tryPromise({ try: register, catch: WebMediaError.from({ _tag: 'Unavailable' }, subject) }), format);

const formats = {
    'video/mp4': Effect.succeed(new Mp4OutputFormat({ fastStart: 'in-memory' })),
    'video/webm': Effect.succeed(new WebMOutputFormat()),
    'video/quicktime': Effect.succeed(new MovOutputFormat({ fastStart: 'in-memory' })),
    'audio/aac': withEncoder(new AdtsOutputFormat(), '@mediabunny/aac-encoder', () =>
        canEncodeAudio('aac')
            .then((native) => (native ? undefined : import('@mediabunny/aac-encoder')))
            .then((loaded) => loaded?.registerAacEncoder()),
    ),
    'audio/flac': withEncoder(new FlacOutputFormat(), '@mediabunny/flac-encoder', () => import('@mediabunny/flac-encoder').then(({ registerFlacEncoder }) => registerFlacEncoder())),
    'audio/mpeg': withEncoder(new Mp3OutputFormat(), '@mediabunny/mp3-encoder', () => import('@mediabunny/mp3-encoder').then(({ registerMp3Encoder }) => registerMp3Encoder())),
    'audio/ogg': Effect.succeed(new OggOutputFormat()),
    'audio/wav': Effect.succeed(new WavOutputFormat()),
};

const convertFile = (file: File, { target, quality, frameRate, muted = false, metadata = 'strip', trim: { start, end } = {} }: MediaConversion) =>
    Stream.callback<typeof MediaConversion.Event.Type, WebMediaError>(
        Effect.fnUntraced(function* (queue) {
            const unreadable = WebMediaError.from({ _tag: 'Unreadable' }, file.name);
            const input = yield* Effect.acquireDisposable(Effect.sync(() => new Input({ source: new BlobSource(file), formats: ALL_FORMATS })));
            const { opening, videos, type } = MediaConversion.fields.target.match(target, {
                File: ({ mime, width }) => ({ opening: formats[mime], videos: [{ ...(width !== undefined && { width }) }], type: mime }),
                Hls: ({ widths, segmentDuration }) => ({ opening: Effect.succeed(new HlsOutputFormat({ segmentFormat: new CmafOutputFormat(), ...(segmentDuration !== undefined && { targetDuration: Duration.toSeconds(segmentDuration) }) })), videos: widths.map((width) => ({ width })), type: undefined }),
            });
            const format = yield* opening;
            const qualityOptions = quality !== undefined && { quality: new Quality(quality) };
            const outputTarget = new PathedTarget(
                `${/^(?<stem>.+?)(?:\.[^.]*)?$/v.exec(file.name)?.groups?.['stem'] ?? file.name}${format.fileExtension}`,
                ({ path, mimeType, isRoot }) => new BufferTarget({ onFinalize: (buffer) => Queue.offerUnsafe(queue, MediaConversion.Event.cases.Written.make({ file: new File([buffer], path, { type: type ?? mimeType }), isRoot })) }),
            );
            const conversion = yield* Effect.acquireRelease(
                Effect.tryPromise({
                    try: () =>
                        Conversion.init({
                            input,
                            output: new Output({ format, target: outputTarget }),
                            tracks: 'primary',
                            video: videos.map((size) => ({ ...size, ...qualityOptions, ...(frameRate !== undefined && { frameRate }) })),
                            audio: { discard: muted, ...qualityOptions },
                            trim: Record.getSomes(Record.map({ start, end }, (time) => Option.map(Option.fromUndefinedOr(time), Duration.toSeconds))),
                            ...(metadata === 'strip' && { tags: {} }),
                            showWarnings: false,
                        }),
                    catch: unreadable,
                }),
                (started) => (started.state === 'canceled' ? Effect.void : Effect.promise(() => started.cancel())),
            );
            const discardReasons = Array.difference(conversion.discardedTracks.map(Struct.get('reason')), ['discarded_by_user', 'max_track_count_reached', 'max_track_count_of_type_reached']);
            yield* conversion.isValid && discardReasons.length === 0 ? Effect.void : WebMediaError.of({ _tag: 'Unsupported' }, file.name, discardReasons);
            conversion.onProgress = (progress) => Queue.offerUnsafe(queue, MediaConversion.Event.cases.Progressed.make({ progress }));
            yield* Effect.tryPromise({ try: () => conversion.execute(), catch: unreadable });
            yield* Queue.end(queue);
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { convertFile };
