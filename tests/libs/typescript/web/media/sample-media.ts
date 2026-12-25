import { registerMp3Encoder } from '@mediabunny/mp3-encoder';
import { Array, Effect } from 'effect';
import { AudioSample, AudioSampleSource, BufferTarget, CanvasSource, getFirstEncodableAudioCodec, getFirstEncodableVideoCodec, Output, Quality, type OutputFormat } from 'mediabunny';

// --- [VALUES] --------------------------------------------------------------------------

const SECONDS = 0.5;
const FRAMES = 10;
const RATE = 48_000;

// --- [FIXTURES] ------------------------------------------------------------------------

const sampleMedia = Effect.fnUntraced(function* (format: OutputFormat) {
    registerMp3Encoder();
    const quality = new Quality('high');
    const target = new BufferTarget();
    const output = new Output({ format, target });
    const [audioCodec, videoCodec] = yield* Effect.promise(() => Promise.all([getFirstEncodableAudioCodec(format.getSupportedAudioCodecs(), { numberOfChannels: 1, sampleRate: RATE }), getFirstEncodableVideoCodec(format.getSupportedVideoCodecs(), { width: 64, height: 48 })]));
    const audio = new AudioSampleSource({ codec: yield* Effect.fromNullishOr(audioCodec), quality });
    output.addAudioTrack(audio);
    const context = yield* Effect.fromNullishOr(new OffscreenCanvas(64, 48).getContext('2d'));
    const video = Array.fromNullishOr(videoCodec).map((codec) => new CanvasSource(context.canvas, { codec, quality }));
    video.forEach((source) => {
        output.addVideoTrack(source);
    });
    yield* Effect.promise(() => output.start());
    using tone = new AudioSample({ data: Float32Array.from({ length: SECONDS * RATE }, (_, frame) => Math.sin((2 * Math.PI * 440 * frame) / RATE) / 2), format: 'f32', numberOfChannels: 1, sampleRate: RATE, timestamp: 0 });
    yield* Effect.promise(() => audio.add(tone));
    yield* Effect.forEach(
        Array.cartesian(video, Array.range(0, FRAMES - 1)),
        ([source, frame]) =>
            Effect.promise(() => {
                context.fillStyle = `hsl(${(360 * frame) / FRAMES} 100% 50%)`;
                context.fillRect(0, 0, 64, 48);
                return source.add((frame * SECONDS) / FRAMES, SECONDS / FRAMES);
            }),
        { discard: true },
    );
    yield* Effect.promise(() => output.finalize());
    return new File([yield* Effect.fromNullishOr(target.buffer)], `sample${format.fileExtension}`, { type: format.mimeType });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { sampleMedia };
