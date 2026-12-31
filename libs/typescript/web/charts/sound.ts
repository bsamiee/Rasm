import { pairs } from 'd3-array';
import { Array, Duration, Effect, Schema } from 'effect';
import { Command } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

const Line = Schema.Array(Schema.Struct({ position: Schema.Finite, height: Schema.NullOr(Schema.Finite) }));
const Voice = Schema.Struct({ duration: Schema.optionalKey(Schema.Duration), pitch: Schema.optionalKey(Schema.Struct({ low: Schema.Finite, high: Schema.Finite })), volume: Schema.optionalKey(Schema.Finite) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const notesOf = (line: typeof Line.Type, start: number, end: number) => {
    const first = line[0]?.position ?? 0;
    const last = line.at(-1)?.position ?? first;
    const times = line.map(({ position }) => start + ((end - start) * (position - first)) / (last - first || 1));
    const edges = [start, ...pairs(times, (before, after) => (before + after) / 2), end];
    return Array.zip(Array.zip(line, times), pairs(edges)).flatMap(([[{ height }, time], [from, until]], index) => (height === null ? [] : [{ height, time, from, until, isFirst: (line[index - 1]?.height ?? null) === null, isLast: (line[index + 1]?.height ?? null) === null }]));
};

const play = (context: AudioContext, line: typeof Line.Type, { duration = Duration.clamp(Duration.millis(50 * line.length), { minimum: Duration.seconds(3), maximum: Duration.seconds(10) }), pitch: { low, high } = { low: 220, high: 880 }, volume = 0.2 }: typeof Voice.Type) =>
    Effect.callback<void>((resume) => {
        const oscillator = new OscillatorNode(context);
        const gainNode = new GainNode(context, { gain: 0 });
        const panner = new StereoPannerNode(context, { pan: 2 * (line[0]?.position ?? 0) - 1 });
        const start = context.currentTime;
        const end = start + Duration.toSeconds(duration);
        const notes = notesOf(line, start, end).map(({ height, ...note }) => ({ ...note, frequency: low * (high / low) ** height }));
        notes.forEach(({ time, frequency }) => {
            oscillator.frequency.exponentialRampToValueAtTime(frequency, time);
        });
        notes
            .filter(({ isFirst }) => isFirst)
            .forEach(({ from, frequency }) => {
                oscillator.frequency.setValueAtTime(frequency, from);
                gainNode.gain.setTargetAtTime(volume, from, 1 / low);
            });
        notes
            .filter(({ isLast }) => isLast)
            .forEach(({ until }) => {
                gainNode.gain.setTargetAtTime(0, until, 1 / low);
            });
        panner.pan.setValueAtTime(2 * (line[0]?.position ?? 0) - 1, start).linearRampToValueAtTime(2 * (line.at(-1)?.position ?? 0) - 1, end);
        oscillator.connect(gainNode).connect(panner).connect(context.destination);
        oscillator.addEventListener('ended', () => resume(Effect.void), { once: true });
        oscillator.start(start);
        oscillator.stop(end);
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ChartSound = Command.make('ChartSound', { mode: 'switch', args: { lines: Schema.Array(Line), ...Voice.fields } }, ({ lines, ...voice }) =>
    Effect.gen(function* () {
        const context = yield* Effect.acquireRelease(
            Effect.sync(() => new AudioContext()),
            (audio) => Effect.promise(() => audio.close()),
        );
        yield* Effect.forEach(lines, (line) => play(context, line, voice), { discard: true });
    }).pipe(Effect.scoped),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChartSound };
