import type { Transition } from '@rasm/web-motion/transition';
import { MotionValue } from '@rasm/web-motion/value';
import { Array, DateTime, Duration, Number, Predicate, Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type KeyOf<Row, Value> = { readonly [Key in keyof Row]-?: Row[Key] extends Value ? Key : never }[keyof Row];

const State = Schema.Struct({
    pace: Schema.Literals(['moving', 'scrolling', 'stepping', 'resting']),
    time: Schema.NullOr(Schema.Finite),
    paused: Schema.NullOr(Schema.Finite),
    stopped: Schema.Finite,
    clock: Schema.Finite,
    lead: Schema.Finite,
    newest: Schema.NullOr(Schema.Finite),
    lag: MotionValue,
    span: MotionValue,
    low: MotionValue,
    high: MotionValue,
    latest: Schema.Record(Schema.String, Schema.Struct({ value: MotionValue, trend: Schema.Literals([-1, 0, 1]) })),
});

interface Feed<Row> {
    readonly rows: readonly Row[];
    readonly x: KeyOf<NoInfer<Row>, Date>;
    readonly y: KeyOf<NoInfer<Row>, number>;
    readonly series?: KeyOf<NoInfer<Row>, string> | ((row: Row) => string);
    readonly window: Duration.Input;
    readonly tolerance?: Duration.Input;
    readonly limits?: (extent: readonly [low: number, high: number]) => readonly [low: number, high: number];
    readonly trend?: { readonly readings?: number; readonly deviations?: number };
}

class LiveWindow<Row> {
    static readonly State = State;

    static readonly pause = (state: typeof State.Type, now: number): typeof State.Type => ({ ...state, paused: state.paused ?? (state.time === null ? now : state.time + state.stopped), pace: 'resting' });

    static readonly nowOf = ({ time, clock, lag }: Pick<typeof State.Type, 'time' | 'clock' | 'lag'>): number => clock - lag.sample(time ?? 0).value;

    readonly #feed: Feed<Row>;

    readonly #window: number;

    readonly #tolerance: number;

    readonly #newest: number | null;

    readonly #lines: Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<Row>>;

    constructor(feed: Feed<Row>) {
        const { rows, series = () => '', window, tolerance = Duration.divideUnsafe(Duration.fromInputUnsafe(window), 20) } = feed;
        this.#feed = feed;
        this.#window = Duration.toMillis(window);
        this.#tolerance = Duration.toMillis(tolerance);
        this.#lines = Array.groupBy(rows, Predicate.isFunction(series) ? series : (row) => String(row[series]));
        const ends = Object.values(this.#lines).map((line) => this.#time(Array.lastNonEmpty(line)));
        this.#newest = ends.length === 0 ? null : Number.ReducerMax.combineAll(ends);
    }

    start(time: number | null = null, stopped = 0): typeof State.Type {
        const clock = this.#newest ?? 0;
        const visibleLines = this.#since(clock - this.#window);
        const [low, high] = this.#extent(visibleLines);
        return State.make({
            pace: 'scrolling',
            time,
            paused: null,
            stopped,
            clock,
            lead: 0,
            newest: this.#newest,
            lag: MotionValue.rest(0),
            span: MotionValue.rest(Math.log(this.#window)),
            low: MotionValue.rest(low),
            high: MotionValue.rest(high),
            latest: Record.map(visibleLines, (line) => ({ value: MotionValue.rest(this.#value(Array.lastNonEmpty(line))), trend: this.#trend(line) })),
        });
    }

    advance(state: typeof State.Type, now: number, { transition, hasMotion }: { readonly transition: Transition; readonly hasMotion: boolean }): typeof State.Type {
        const missed = now - (state.paused ?? now);
        const stopped = state.stopped + missed;
        const time = now - stopped;
        const passed = time - (state.time ?? time) + missed;
        const waits = Math.min(passed, state.lead * (1 - Math.exp(-passed / this.#tolerance)));
        const advancedClock = state.clock + passed - waits;
        const ahead = advancedClock - (this.#newest ?? advancedClock);
        const arrived = this.#newest !== state.newest;
        const restarts = state.newest === null || this.#newest === null || this.#newest < state.newest || (arrived && Math.abs(ahead) > this.#window);
        const correction = arrived ? Math.max(0, -ahead) : 0;
        const lead = arrived ? Math.max(0, ahead) : state.lead - waits;
        const owed = missed === 0 ? correction : Math.min(advancedClock + correction - state.clock, this.#window);
        const currentLag = state.lag.sample(time);
        const lag = owed === 0 ? state.lag : MotionValue.make({ from: currentLag.value + owed, to: 0, velocity: currentLag.velocity, startTime: time, transition });
        return restarts ? this.start(time, stopped) : this.#settle({ ...state, time, paused: null, stopped, clock: advancedClock + correction, lead, newest: this.#newest, lag }, time, { transition, hasMotion });
    }

    frame({ time, clock, lag, span, low, high, latest }: typeof State.Type) {
        const { x, y } = this.#feed;
        const read = (value: MotionValue) => value.sample(time ?? 0).value;
        const now = LiveWindow.nowOf({ time, clock, lag });
        const since = now - Math.exp(read(span));
        const end = DateTime.toDateUtc(DateTime.makeUnsafe(now));
        const linesByName = Record.map(this.#since(since), (line, name) => {
            const last = Array.lastNonEmpty(line);
            const { value = MotionValue.rest(this.#value(last)), trend = 0 } = latest[name] ?? {};
            const edge = { ...last, [y]: read(value) };
            return { rows: [...Array.initNonEmpty(line), edge], extension: now > this.#time(last) ? [{ ...edge, [x]: end }] : [], latest: { value: read(value), ...(this.#feed.trend !== undefined && { trend }) } };
        });
        const lines = Object.values(linesByName);
        return {
            x: [DateTime.toDateUtc(DateTime.makeUnsafe(since)), end] as const,
            y: [read(low), read(high)] as const,
            rows: lines.flatMap(({ rows, extension }): readonly Row[] => [...rows, ...extension]),
            latest: Record.map(linesByName, (line) => line.latest),
            extensions: new Set<unknown>(lines.flatMap(({ extension }) => extension)),
        };
    }

    #settle(state: typeof State.Type, time: number, { transition, hasMotion }: { readonly transition: Transition; readonly hasMotion: boolean }): typeof State.Type {
        const visibleLines = this.#since(state.clock - this.#window);
        const [low, high] = this.#extent(visibleLines);
        const toward = (value: MotionValue, to: number) => value.retarget(to, time, transition);
        const axes = { lag: state.lag, span: toward(state.span, Math.log(this.#window)), low: toward(state.low, low), high: toward(state.high, high) };
        const latest = Record.map(visibleLines, (line, name) => {
            const to = this.#value(Array.lastNonEmpty(line));
            const { value = MotionValue.rest(to), trend } = state.latest[name] ?? {};
            return { value: toward(value, to), trend: this.#trend(line, trend) };
        });
        const settled = [...Object.values(axes), ...Object.values(latest).map(({ value }) => value)].every((value) => value.sample(time).settled);
        const running = hasMotion ? 'scrolling' : 'stepping';
        return State.make({ ...state, ...axes, latest, pace: settled ? running : 'moving' });
    }

    #trend(line: readonly Row[], previous: -1 | 0 | 1 = 0): -1 | 0 | 1 {
        const { trend } = this.#feed;
        const { readings = 10, deviations = 2.58 } = trend ?? {};
        const recent = line.slice(-readings).map((row) => this.#value(row));
        const { length } = recent;
        const riseCount = trend === undefined ? 0 : Number.sumAll(recent.flatMap((later, index) => recent.slice(0, index).map((earlier) => Math.sign(later - earlier))));
        const direction = Number.sign(riseCount);
        return direction === previous || Math.abs(riseCount) > deviations * Math.sqrt((length * (length - 1) * (2 * length + 5)) / 18) ? direction : 0;
    }

    #time(row: Row): number {
        return globalThis.Number(row[this.#feed.x]);
    }

    #value(row: Row): number {
        return globalThis.Number(row[this.#feed.y]);
    }

    #since(since: number): Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<Row>> {
        return Record.map(this.#lines, (line) => {
            const from = line.findLastIndex((row) => this.#time(row) <= since);
            const visibleRows = line.slice(Math.max(0, from));
            return Array.isReadonlyArrayNonEmpty(visibleRows) ? visibleRows : line;
        });
    }

    #extent(visibleLines: Record.ReadonlyRecord<string, readonly Row[]>): readonly [low: number, high: number] {
        const { limits = roomy } = this.#feed;
        const values = Object.values(visibleLines).flatMap((line) => line.map((row) => this.#value(row)));
        return values.length === 0 ? [0, 1] : limits([Number.ReducerMin.combineAll(values), Number.ReducerMax.combineAll(values)]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const roomy = ([low, high]: readonly [low: number, high: number]): readonly [low: number, high: number] => {
    const room = 0.12 * (high - low || Math.abs(high) || 1);
    return [low - room, high + room];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { LiveWindow };
