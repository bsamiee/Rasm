import { registerMp3Encoder } from '@mediabunny/mp3-encoder';
import { Array, Effect, Function } from 'effect';
import { AudioSample, AudioSampleSource, BufferTarget, CanvasSource, getFirstEncodableAudioCodec, getFirstEncodableVideoCodec, type MetadataTags, Mp3OutputFormat, Output, type OutputFormat, Quality } from 'mediabunny';

// --- [VALUES] --------------------------------------------------------------------------

const RATE = 48_000;
const PIECES = 50;

// --- [FIXTURES] ------------------------------------------------------------------------

const sampleMedia = Effect.fnUntraced(function* (format: OutputFormat, { colors = ['red', 'lime', 'lime', 'blue'], tags = {}, seconds = 1 }: { readonly colors?: readonly string[]; readonly tags?: MetadataTags; readonly seconds?: number } = {}) {
    yield* format instanceof Mp3OutputFormat ? Effect.sync(registerMp3Encoder) : Effect.void;
    const quality = new Quality('high');
    const target = new BufferTarget();
    const output = new Output({ format, target });
    output.setMetadataTags(tags);
    const [audioCodec, videoCodec] = yield* Effect.promise(() => Promise.all([getFirstEncodableAudioCodec(format.getSupportedAudioCodecs(), { numberOfChannels: 1, sampleRate: RATE }), getFirstEncodableVideoCodec(format.getSupportedVideoCodecs(), { width: 64, height: 48 })]));
    const audio = new AudioSampleSource({ codec: yield* Effect.fromNullishOr(audioCodec), quality });
    output.addAudioTrack(audio);
    const context = yield* Effect.fromNullishOr(new OffscreenCanvas(64, 48).getContext('2d'));
    const video = Array.fromNullishOr(videoCodec).map((codec) => new CanvasSource(context.canvas, { codec, quality, keyFrameInterval: 0.25 }));
    video.forEach((source) => {
        output.addVideoTrack(source);
    });
    yield* Effect.promise(() => output.start());
    yield* Effect.forEach(
        Array.makeBy(seconds * PIECES, Function.identity),
        (piece) =>
            Effect.promise(async () => {
                using tone = new AudioSample({ data: Float32Array.from({ length: RATE / PIECES }, (_, frame) => Math.sin(2 * Math.PI * 440 * (piece / PIECES + frame / RATE)) / 2), format: 'f32', numberOfChannels: 1, sampleRate: RATE, timestamp: piece / PIECES });
                await audio.add(tone);
            }),
        { discard: true },
    );
    yield* Effect.forEach(
        Array.cartesian(
            video,
            Array.map(colors, (color, index) => ({ color, index })),
        ),
        ([source, { color, index }]) =>
            Effect.promise(() => {
                context.fillStyle = color;
                context.fillRect(0, 0, 64, 48);
                return source.add((index * seconds) / colors.length, seconds / colors.length);
            }),
        { discard: true },
    );
    yield* Effect.promise(() => output.finalize());
    return new File([yield* Effect.fromNullishOr(target.buffer)], `sample${format.fileExtension}`, { type: format.mimeType });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { sampleMedia };
