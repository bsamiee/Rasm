import { basename } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Report, Row } from '@rasm/agent-report';
import { Format } from '@rasm/format';
import { ApplicationEntry } from '@rasm/macos-automation/application/catalog';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Folders } from '@rasm/mcp/cli';
import { Handle } from '@rasm/mcp/server';
import { Array, BigDecimal, Context, DateTime, Effect, Formatter, Option, Order, Predicate, Record, Result, Schema, String, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { Outline } from '#/outline';
import { Target } from '#/target';
import type { Tools } from '#/tools';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIGITS: ReadonlyMap<string, string> = new Map(
    Intl.supportedValuesOf('numberingSystem').flatMap((system) => {
        const formatter = new Intl.NumberFormat('en', { numberingSystem: system, useGrouping: false });
        return Array.makeBy(10, (digit) => [formatter.format(digit), `${digit}`] as const).filter(([rendered]) => /^\p{Nd}$/u.test(rendered));
    }),
);
const BY_NUMERIC = Order.mapInput(BigDecimal.Order, ({ numeric }: { readonly numeric: BigDecimal.BigDecimal }) => numeric);

// --- [MODELS] --------------------------------------------------------------------------

const LogRecord = Schema.fromJsonString(Schema.Struct({ timestamp: Schema.DateTimeUtcFromString, severity_text: Schema.String, scope: Schema.optionalKey(Schema.String), body: Schema.String, attributes: Schema.optionalKey(Schema.Record(Schema.String, Schema.Json)) }));

// --- [SERVICES] ------------------------------------------------------------------------

const Logs = Context.Reference<(row: ApplicationEntry) => Effect.Effect<(typeof AutomationClient.Diagnostics.Type)['folders'], Error>>('@rasm/application-tools/diagnostics/Logs', { defaultValue: () => () => Effect.succeed([]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseNumeral = (value: string) => Option.map(BigDecimal.fromString([...value].map((char) => DIGITS.get(char) ?? char).join('')), (numeric) => ({ value, numeric }));
const coalesce = (entries: readonly { readonly at: Option.Option<DateTime.Utc>; readonly text: string }[]): readonly Row[] => {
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
        const span = Option.map(Option.all([Array.lastNonEmpty(run).at, Array.headNonEmpty(run).at]), (ends) => Array.dedupe(ends.map(DateTime.formatIso)).join(' to '));
        return new Row({ head: [...Option.toArray(span), ...(run.length > 1 ? [Report.format.count(run.length, { other: 'times' })] : [])], value: text.join('') });
    });
};
const Diagnostics = {
    Logs,
    run: Effect.fnUntraced(function* ({ application, ...query }: Tool.Parameters<typeof Tools.diagnostics>) {
        const [server, { logs: logFolder }] = yield* Effect.all([AutomationClient, Folders]);
        const read = yield* UndefinedOr.match(application, {
            onUndefined: () => Effect.succeed({ folders: [{ url: pathToFileURL(logFolder), glob: '*.log' }] }),
            onDefined: Effect.fnUntraced(function* (given: string) {
                const [row, handle, logs] = yield* Effect.all([Target.resolve(given), Handle, Logs]);
                const [rows, target, folders] = yield* Effect.all([SubscriptionRef.get(server.running), handle.get(Target), logs(row)]);
                return { application: { url: row.url, ...Option.getOrUndefined(Option.map(Array.head(ApplicationEntry.instancesOf(rows, target)(row).matched), Struct.pick(['instance']))) }, folders };
            }),
        });
        const { reports, samples, logs, unified, unreadable } = yield* server.diagnostics({ ...query, ...read });
        const recorded = logs.map(({ file, text }) =>
            Option.match(Schema.decodeOption(LogRecord)(text), {
                onNone: () => ({ file, at: Option.none<DateTime.Utc>(), text }),
                onSome: ({ timestamp, severity_text, scope, body, attributes = {} }) => ({
                    file,
                    at: Option.some(timestamp),
                    text: [[severity_text, ...Array.fromNullishOr(scope), body].join(' '), ...Record.collect(attributes, (key, value) => `${key} ${Predicate.isString(value) ? Format.quoted(value) : Formatter.format(value)}`)].join(', '),
                }),
            }),
        );
        const logged = Result.match(unified, {
            onFailure: ({ message }) => [{ value: message }],
            onSuccess: (events) => {
                const entries = events.map(({ timestamp, messageType, subsystem, category, processImagePath, senderImagePath, eventMessage }) => ({
                    process: basename(processImagePath),
                    at: Option.some(timestamp),
                    text: [messageType, subsystem, category, ...(senderImagePath === processImagePath ? [] : [`from ${basename(senderImagePath)}`]), eventMessage].filter(String.isNonEmpty).join(' '),
                }));
                return Record.collect(
                    Array.groupBy(entries, ({ process }) => process),
                    (value, run) => ({ value, rows: coalesce(run) }),
                );
            },
        });
        const lines = [
            ...reports.map((report) => new Row({ head: [report.kind, DateTime.formatIso(report.date)], value: Format.path(report.url), rows: Report.of(Struct.pick(report, ['event', 'exception', 'termination'])).rows })),
            ...Report.of({ samples: samples.map(Format.path), unreadable }).rows,
            ...Record.collect(
                Array.groupBy(recorded, ({ file }) => file),
                (file, run) => new Row({ head: ['log'], value: Format.path(file), rows: coalesce(run) }),
            ),
            ...logged.map((stated) => new Row({ head: ['unified log'], ...stated })),
        ];
        return new Report({ rows: Array.isReadonlyArrayEmpty(lines) ? [new Row({ head: [Outline.noun('match').other], value: Report.format.count(lines.length) })] : lines });
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Diagnostics };
