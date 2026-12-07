import { pathToFileURL } from 'node:url';
import { Digits } from '@rasm/format/digits';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Cli } from '@rasm/mcp/cli';
import { Server } from '@rasm/mcp/server';
import { Array, BigDecimal, Context, type DateTime, Effect, Formatter, Option, Order, Record, Result, Schema, String, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { Target } from '#/target';
import type { Tools } from '#/tools';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BY_NUMERIC = Order.mapInput(BigDecimal.Order, ({ numeric }: { readonly numeric: BigDecimal.BigDecimal }) => numeric);

// --- [MODELS] --------------------------------------------------------------------------

const LogRecord = Schema.fromJsonString(Schema.Struct({ timestamp: Schema.DateTimeUtcFromString, severity_text: Schema.String, scope: Schema.optionalKey(Schema.String), body: Schema.String, attributes: Schema.optionalKey(Schema.Record(Schema.String, Schema.Json)) }));

// --- [SERVICES] ------------------------------------------------------------------------

const Logs = Context.Reference<(row: Effect.Success<typeof Target.current>['row']) => Effect.Effect<(typeof AutomationClient.Diagnostics.Type)['folders'], Error>>('@rasm/automation-tools/diagnostics/Logs', { defaultValue: () => () => Effect.succeed([]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseNumeral = (value: string) => Option.map(BigDecimal.fromString(Digits.fold(value)), (numeric) => ({ value, numeric }));
const coalesce = (entries: readonly { readonly at: Option.Option<DateTime.Utc>; readonly text: string }[]) => {
    const split = entries.map(({ at, text }) => ({ at, pieces: String.split(text, /(?<numeral>\p{Nd}+(?:\.\p{Nd}+)?)/u) }));
    const alike = Array.groupBy(split, ({ pieces }) => pieces.filter((_, index) => index % 2 === 0).join('\0'));
    return Record.collect(alike, (_, run) => {
        const text = Array.headNonEmpty(run).pieces.map((piece, index) => {
            if (index % 2 === 0) {
                return piece;
            }
            const spelled = Array.map(run, ({ pieces }) => pieces[index] ?? piece);
            return Option.match(Option.all(Array.map(spelled, parseNumeral)), {
                onNone: () => (Array.dedupe(spelled).length === 1 ? piece : `${Array.headNonEmpty(spelled)} to ${Array.lastNonEmpty(spelled)}`),
                onSome: (values) => {
                    const [low, high] = [Array.min(values, BY_NUMERIC), Array.max(values, BY_NUMERIC)];
                    return BigDecimal.equals(low.numeric, high.numeric) ? piece : `${low.value} to ${high.value}`;
                },
            });
        });
        return { first: Array.lastNonEmpty(run).at, last: Array.headNonEmpty(run).at, times: run.length, text: text.join('') };
    });
};
const Diagnostics = {
    Logs,
    run: Effect.fnUntraced(function* ({ application, ...query }: Tool.Parameters<typeof Tools.diagnostics>) {
        const [server, { logs: logFolder }] = yield* Effect.all([AutomationClient, Cli]);
        const read = yield* UndefinedOr.match(application, {
            onUndefined: () => Effect.succeed({ folders: [{ url: pathToFileURL(logFolder), glob: '*.log' }] }),
            onDefined: Effect.fnUntraced(function* (given: string) {
                const [row, handle, logs] = yield* Effect.all([Target.resolve(given), Server.Handle, Logs]);
                const [rows, target, folders] = yield* Effect.all([SubscriptionRef.get(server.running), handle.get(Target), logs(row)]);
                return { application: { url: row.url, ...Array.head(target.matching(rows)(row).matched).pipe(Option.map(Struct.pick(['instance'])), Option.getOrUndefined) }, folders };
            }),
        });
        const { reports, samples, logs, unified, unreadable } = yield* server.diagnostics({ ...query, ...read });
        const recorded = logs.map(({ file, text }) =>
            Option.match(Schema.decodeOption(LogRecord)(text), {
                onNone: () => ({ file, at: Option.none<DateTime.Utc>(), text }),
                onSome: ({ timestamp, severity_text, scope, body, attributes = {} }) => ({
                    file,
                    at: Option.some(timestamp),
                    text: [[severity_text, ...Array.fromNullishOr(scope), body].join(' '), ...Record.collect(attributes, (key, value) => `${key} ${Formatter.format(value)}`)].join(', '),
                }),
            }),
        );
        return {
            reports: reports.map((report) => ({ path: Target.path(report.url), ...Struct.omit(report, ['url']) })),
            samples: samples.map(Target.path),
            logs: Record.collect(
                Array.groupBy(recorded, ({ file }) => file),
                (file, run) => ({ file: Target.path(file), entries: coalesce(run) }),
            ),
            unified: unified.pipe(
                Result.map((events) =>
                    Record.collect(
                        Array.groupBy(events, ({ process }) => process),
                        (process, run) => ({
                            process,
                            entries: coalesce(run.map(({ date, level, subsystem, category, sender, composedMessage }) => ({ at: Option.some(date), text: [...Array.fromNullishOr(level), subsystem, category, `from ${sender}`, composedMessage].filter(String.isNonEmpty).join(' ') }))),
                        }),
                    ),
                ),
                Result.getOrElse(Array.empty),
            ),
            unreadable: [...unreadable, ...unified.pipe(Result.getFailure, Option.map(Struct.get('message')), Option.toArray)],
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Diagnostics };
