import { Array, Duration, Effect, Schema } from 'effect';
import { Command } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

const Line = Schema.Array(Schema.Struct({ across: Schema.Finite, up: Schema.NullOr(Schema.Finite) }));

const Voice = Schema.Struct({ duration: Schema.optionalKey(Schema.Duration), pitch: Schema.optionalKey(Schema.Struct({ low: Schema.Finite, high: Schema.Finite })), volume: Schema.optionalKey(Schema.Finite) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const notesOf = (line: typeof Line.Type, start: number, end: number) => {
    const first = line[0]?.across ?? 0;
    const last = line.at(-1)?.across ?? first;
    const times = line.map(({ across }) => start + ((end - start) * (across - first)) / (last - first || 1));
    const edges = [start, ...Array.zipWith(times, times.slice(1), (before, after) => (before + after) / 2), end];
    return Array.zip(Array.zip(line, times), Array.window(edges, 2)).flatMap(([[{ up }, at], [from, until]], index) => (up === null ? [] : [{ up, at, from, until, opens: (line[index - 1]?.up ?? null) === null, closes: (line[index + 1]?.up ?? null) === null }]));
};

const play = (context: AudioContext, line: typeof Line.Type, { duration = Duration.clamp(Duration.millis(50 * line.length), { minimum: Duration.seconds(3), maximum: Duration.seconds(10) }), pitch: { low, high } = { low: 220, high: 880 }, volume = 0.2 }: typeof Voice.Type) =>
    Effect.callback<void>((resume) => {
        const tone = new OscillatorNode(context);
        const level = new GainNode(context, { gain: 0 });
        const side = new StereoPannerNode(context, { pan: 2 * (line[0]?.across ?? 0) - 1 });
        const start = context.currentTime;
        const end = start + Duration.toSeconds(duration);
        const notes = notesOf(line, start, end).map(({ up, ...note }) => ({ ...note, frequency: low * (high / low) ** up }));
        notes.forEach(({ at, frequency }) => {
            tone.frequency.exponentialRampToValueAtTime(frequency, at);
        });
        notes
            .filter(({ opens }) => opens)
            .forEach(({ from, frequency }) => {
                tone.frequency.setValueAtTime(frequency, from);
                level.gain.setTargetAtTime(volume, from, 1 / low);
            });
        notes
            .filter(({ closes }) => closes)
            .forEach(({ until }) => {
                level.gain.setTargetAtTime(0, until, 1 / low);
            });
        side.pan.setValueAtTime(2 * (line[0]?.across ?? 0) - 1, start).linearRampToValueAtTime(2 * (line.at(-1)?.across ?? 0) - 1, end);
        tone.connect(level).connect(side).connect(context.destination);
        tone.addEventListener('ended', () => resume(Effect.void), { once: true });
        tone.start(start);
        tone.stop(end);
    });

const ChartSound = Command.make('ChartSound', { mode: 'switch', args: { lines: Schema.Array(Line), ...Voice.fields } }, ({ lines, ...voice }) =>
    Effect.gen(function* () {
        const context = yield* Effect.acquireRelease(
            Effect.sync(() => new AudioContext()),
            (held) => Effect.promise(() => held.close()),
        );
        yield* Effect.forEach(lines, (line) => play(context, line, voice), { discard: true });
    }).pipe(Effect.scoped),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChartSound };
