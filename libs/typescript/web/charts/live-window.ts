import type { Transition } from '@rasm/web-motion/transition';
import { MotionValue } from '@rasm/web-motion/value';
import { Array, Duration, Number, Option, Predicate, Record, Schema } from 'effect';
import { dateOf } from '#/date-of';
import type { Track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const SLEW = 0.25;

// --- [TYPES] ---------------------------------------------------------------------------

const State = Schema.Struct({ pace: Schema.Literals(['moving', 'scrolling', 'stepping']), time: Schema.NullOr(Schema.Finite), clock: Schema.Finite, newest: Schema.NullOr(Schema.Finite), lag: MotionValue, span: MotionValue, low: MotionValue, high: MotionValue, latest: Schema.Record(Schema.String, MotionValue) });

class LiveWindow<Row> {
    static readonly State = State;

    readonly #track: Track<Row>;

    readonly #window: number;

    readonly #newest: number | null;

    readonly #lines: Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<Row>>;

    constructor(track: Track<Row>) {
        const newest = track.rows.at(-1);
        this.#track = track;
        this.#window = Duration.toMillis(track.window);
        this.#newest = newest === undefined ? null : this.#time(newest);
        const { series = () => '' } = track;
        this.#lines = Array.groupBy(track.rows, Predicate.isFunction(series) ? series : (row) => String(row[series]));
    }

    start(time: number | null = null): typeof State.Type {
        const clock = this.#newest ?? 0;
        const shown = this.#since(clock - this.#window);
        const { low, high } = this.#extent(shown);
        return State.make({ pace: 'scrolling', time, clock, newest: this.#newest, lag: MotionValue.rest(0), span: MotionValue.rest(Math.log(this.#window)), low: MotionValue.rest(low), high: MotionValue.rest(high), latest: Record.map(shown, (line) => MotionValue.rest(this.#value(Array.lastNonEmpty(line)))) });
    }

    advance(state: typeof State.Type, time: number, motion: { readonly transition: Transition; readonly moves: boolean }): typeof State.Type {
        const run = state.clock + time - (state.time ?? time);
        return Option.all([Option.fromNullOr(state.newest), Option.fromNullOr(this.#newest)]).pipe(
            Option.filter(([before, newest]) => newest >= before && newest - run <= this.#window),
            Option.match({ onNone: () => this.start(time), onSome: ([before, newest]) => this.#follow({ ...state, time, clock: run }, motion, { newest, arrived: newest > before }) }),
        );
    }

    frame({ time, clock, lag, span, low, high, latest }: typeof State.Type, transition: Transition) {
        const { x, y, momentum = 5 } = this.#track;
        const read = (value: MotionValue) => value.at(time ?? 0, transition).value;
        const now = clock - read(lag);
        const since = now - Math.exp(read(span));
        const range = [read(low), read(high)] as const;
        const lines = Record.map(this.#since(since), (line, name) => {
            const last = Array.lastNonEmpty(line);
            const value = latest[name] === undefined ? this.#value(last) : read(latest[name]);
            const edge = { ...last, [y]: value };
            const before = line[line.length - momentum] ?? last;
            return { rows: [...Array.initNonEmpty(line), edge], extension: now > this.#time(last) ? [{ ...edge, [x]: dateOf(now) }] : [], latest: { value, trend: (this.#value(last) - this.#value(before)) / (range[1] - range[0] || 1) } };
        });
        const drawn = Object.values(lines);
        return { x: [dateOf(since), dateOf(now)] as const, y: range, rows: drawn.flatMap(({ rows, extension }): readonly Row[] => [...rows, ...extension]), latest: Record.map(lines, (line) => line.latest), extensions: new Set<unknown>(drawn.flatMap(({ extension }) => extension)) };
    }

    #follow({ time, clock: run, ...state }: typeof State.Type & { readonly time: number }, { transition, moves }: { readonly transition: Transition; readonly moves: boolean }, { newest, arrived }: { readonly newest: number; readonly arrived: boolean }): typeof State.Type {
        const lead = arrived ? run - newest : 0;
        const jump = -lead * (lead > 0 ? SLEW : 1);
        const clock = run + jump;
        const behind = state.lag.at(time, transition);
        const shown = this.#since(clock - this.#window);
        const { low, high } = this.#extent(shown);
        const toward = (value: MotionValue, to: number) => value.toward(to, time, transition);
        const axes = { lag: jump === 0 ? state.lag : MotionValue.make({ from: behind.value + jump, to: 0, velocity: behind.velocity, since: time }), span: toward(state.span, Math.log(this.#window)), low: toward(state.low, low), high: toward(state.high, high) };
        const latest = Record.map(shown, (line, name) => {
            const value = this.#value(Array.lastNonEmpty(line));
            return toward(state.latest[name] ?? MotionValue.rest(value), value);
        });
        const settled = [...Object.values(axes), ...Object.values(latest)].every((value) => value.at(time, transition).settled);
        const pace = settled ? 'scrolling' : 'moving';
        return State.make({ pace: moves ? pace : 'stepping', time, clock, newest, ...axes, latest });
    }

    #time(row: Row): number {
        return globalThis.Number(row[this.#track.x]);
    }

    #value(row: Row): number {
        return globalThis.Number(row[this.#track.y]);
    }

    #since(since: number): Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<Row>> {
        return Record.map(this.#lines, (line) => {
            const shown = line.slice(
                Math.max(
                    0,
                    line.findLastIndex((row) => this.#time(row) <= since),
                ),
            );
            return Array.isReadonlyArrayNonEmpty(shown) ? shown : line;
        });
    }

    #extent(shown: Record.ReadonlyRecord<string, readonly Row[]>) {
        const { range = [], padding = 0.12 } = this.#track;
        const values = [...range, ...Object.values(shown).flatMap((line) => line.map((row) => this.#value(row)))];
        const low = Number.ReducerMin.combineAll(values);
        const high = Number.ReducerMax.combineAll(values);
        const room = padding * (high - low || Math.abs(high) || 1);
        return values.length === 0 ? { low: 0, high: 1 } : { low: low - room, high: high + room };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { LiveWindow };
