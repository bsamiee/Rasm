import { Array, Duration, Effect, Option, Queue, Record, Stream, Struct } from 'effect';
import { AdtsOutputFormat, ALL_FORMATS, BlobSource, BufferTarget, CmafOutputFormat, FlacOutputFormat, HlsOutputFormat, Input, Conversion as MediabunnyConversion, MovOutputFormat, Mp3OutputFormat, Mp4OutputFormat, OggOutputFormat, Output, PathedTarget, Quality, WavOutputFormat, WebMOutputFormat } from 'mediabunny';
import { WebMediaError } from '#/errors';
import { Conversion } from '#/ingest/conversion';

// --- [VALUES] --------------------------------------------------------------------------

const formats = {
    'video/mp4': new Mp4OutputFormat({ fastStart: 'in-memory' }),
    'video/webm': new WebMOutputFormat(),
    'video/quicktime': new MovOutputFormat({ fastStart: 'in-memory' }),
    'audio/aac': new AdtsOutputFormat(),
    'audio/flac': new FlacOutputFormat(),
    'audio/mpeg': new Mp3OutputFormat(),
    'audio/ogg': new OggOutputFormat(),
    'audio/wav': new WavOutputFormat(),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const convertFile = (file: File, { target, quality, frameRate, muted = false, trim: { start, end } = {} }: Conversion) =>
    Stream.callback<typeof Conversion.Event.Type, WebMediaError>(
        Effect.fnUntraced(function* (queue) {
            const unreadable = WebMediaError.from({ _tag: 'Unreadable' }, file.name);
            const input = yield* Effect.acquireDisposable(Effect.sync(() => new Input({ source: new BlobSource(file), formats: ALL_FORMATS })));
            const { format, videos } = Conversion.fields.target.match(target, {
                File: ({ mime, width }) => ({ format: formats[mime], videos: [{ ...(width !== undefined && { width }) }] }),
                Hls: ({ widths, segment }) => ({ format: new HlsOutputFormat({ segmentFormat: new CmafOutputFormat(), ...(segment !== undefined && { targetDuration: Duration.toSeconds(segment) }) }), videos: widths.map((width) => ({ width })) }),
            });
            const tuned = quality !== undefined && { quality: new Quality(quality) };
            const written = new PathedTarget(
                `${/^(?<stem>.+?)(?:\.[^.]*)?$/v.exec(file.name)?.groups?.['stem'] ?? file.name}${format.fileExtension}`,
                ({ path, mimeType, isRoot }) => new BufferTarget({ onFinalize: (buffer) => Queue.offerUnsafe(queue, Conversion.Event.cases.Written.make({ file: new File([buffer], path, { type: mimeType }), isRoot })) }),
            );
            const conversion = yield* Effect.acquireRelease(
                Effect.tryPromise({
                    try: () =>
                        MediabunnyConversion.init({
                            input,
                            output: new Output({ format, target: written }),
                            tracks: 'primary',
                            video: videos.map((sized) => ({ ...sized, ...tuned, ...(frameRate !== undefined && { frameRate }) })),
                            audio: { discard: muted, ...tuned },
                            trim: Record.getSomes(Record.map({ start, end }, (at) => Option.map(Option.fromUndefinedOr(at), Duration.toSeconds))),
                            showWarnings: false,
                        }),
                    catch: unreadable,
                }),
                (begun) => (begun.state === 'canceled' ? Effect.void : Effect.promise(() => begun.cancel())),
            );
            const lost = Array.difference(conversion.discardedTracks.map(Struct.get('reason')), ['discarded_by_user', 'max_track_count_reached', 'max_track_count_of_type_reached']);
            yield* conversion.isValid && lost.length === 0 ? Effect.void : WebMediaError.of({ _tag: 'Unsupported' }, file.name, lost);
            conversion.onProgress = (progress) => Queue.offerUnsafe(queue, Conversion.Event.cases.Progressed.make({ progress }));
            yield* Effect.tryPromise({ try: () => conversion.execute(), catch: unreadable });
            yield* Queue.end(queue);
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { convertFile };
