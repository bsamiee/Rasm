import { Bash } from '@rasm/claude-mods/session/bash';
import { Format } from '@rasm/intl/format';
import { ProcessTable } from '@rasm/process/table';
import { Array, ByteSize, Cause, Data, DateTime, Duration, Effect, Equal, FileSystem, Match, Option, Path, Record, Schedule, Schema, Stream, Struct } from 'effect';
import type { ChildProcess } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const ANSWER = { bytes: ByteSize.mebibytes(4), token: /^\s*(?<word>\S{1,64})\s*$/v } as const;
const MODEL = ['--model', '-m'] as const;
const SAMPLES = 4;
const FORMAT = new Format({ locales: 'en' });

// --- [TYPES] ---------------------------------------------------------------------------

type Processes = Effect.Success<ProcessTable['Service']['processes']>;

const Fields = Schema.Record(Schema.String, Schema.Json);

class ExternalCommand extends Data.Class<{ readonly label: string; readonly model: Option.Option<string>; readonly cwd: string; readonly files: readonly string[]; readonly process: ChildProcess.StandardCommand }> {
    static readonly read = Effect.fnUntraced(
        function* (source: string, agentId?: string) {
            const shell = yield* Bash.use((bash) => bash.shell(agentId));
            const script = yield* shell.parse(source);
            const process = yield* shell.command(script);
            const invocations = (yield* script.invocations).filter(({ contexts }) => Array.isReadonlyArrayEmpty(contexts));
            const invocation = yield* Effect.fromOption(Array.findFirst(invocations, ({ program }) => program._tag !== 'Shell'));
            const { label, words } = invocation;
            const following = Option.isNone(invocation.arguments.usage)
                ? Option.flatMap(
                      Array.findFirstIndex(words, (word) => word.spells(...MODEL)),
                      (index) => Array.get(words, index + 1),
                  )
                : Option.none();
            const fields = invocations.flatMap(({ writes, words: commandWords }) => [...writes, ...commandWords.slice(1).map(Struct.get('field'))]);
            return new ExternalCommand({
                label: label === '' ? source : label,
                model: Option.flatMap(
                    Option.orElse(Array.head(invocation.flagValues('--model')), () => following),
                    ({ text }) => text,
                ),
                cwd: shell.path.resolve(),
                files: Array.dedupe(Array.getSomes(fields.map(({ text }) => text)).map((word) => shell.path.resolve(word))),
                process,
            });
        },
        Effect.mapError(({ message }) => message),
    );

    static readonly awaitIdle = (pid: number, duration: Duration.Duration) =>
        Stream.fromEffectSchedule(
            Effect.tapError(sample(pid), (error) => Effect.logWarning('quiet time unread', Cause.fail(error))),
            Schedule.spaced(Duration.divideUnsafe(duration, SAMPLES)),
        ).pipe(
            Stream.sliding(SAMPLES + 1),
            Stream.filter((window) => window.every(Equal.equals(Array.headNonEmpty(window)))),
            Stream.runHead,
            Effect.flatMap(Effect.fromOption),
            Effect.map((window) => {
                const { processes, cpu, write } = Array.headNonEmpty(window);
                return [`${FORMAT.count(processes.length, { one: 'process', other: 'processes' })} held unchanged at ${Duration.format(cpu)} of cpu time over ${Duration.format(duration)}`, ...Option.toArray(write).map(({ path, modified }) => `last write to ${path} at ${DateTime.formatIso(modified)}`)];
            }),
        );

    describeWrites = Effect.fnUntraced(function* (this: ExternalCommand, since: DateTime.Utc) {
        const { cwd, files } = this;
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const from = since.pipe(DateTime.startOf('second'), DateTime.toDate);
        const stats = yield* Effect.forEach(files, (file) => Effect.option(Effect.map(fs.stat(file), ({ type, mtime, size }) => ({ file, size, isFresh: type === 'File' && Option.exists(mtime, (date) => date >= from) }))));
        return yield* Effect.forEach(
            Array.getSomes(stats).filter(({ isFresh }) => isFresh),
            Effect.fnUntraced(function* ({ file, size }) {
                const facts = yield* ByteSize.isLessThanOrEqualTo(size, ANSWER.bytes) ? Effect.map(fs.readFileString(file), summarize) : Effect.succeed([]);
                const relative = path.relative(cwd, file);
                return [`wrote ${Option.match(path.resolveWithin(cwd, relative), { onNone: () => file, onSome: () => relative })}`, ByteSize.format(size), ...facts].join(', ');
            }),
        );
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFields = Schema.decodeOption(Schema.fromJsonString(Fields));
const isFields = Schema.is(Fields);

const subtree = (processes: Processes, root: Processes[number]): Processes => [root, ...processes.filter(({ parentPid }) => parentPid === root.pid).flatMap((child) => subtree(processes, child))];

const sample = Effect.fnUntraced(function* (pid: number) {
    const [fs, table] = yield* Effect.all([FileSystem.FileSystem, ProcessTable]);
    const running = yield* table.processes;
    const root = yield* Effect.fromOption(Array.findFirst(running, (process) => process.pid === pid));
    const processes = subtree(running, root);
    const [writes, cpu] = yield* Effect.all([table.filesOpenForWrite(processes), table.cpuTime(processes)], { concurrency: 'unbounded' });
    const isWritten = ({ path }: (typeof writes)[number]) =>
        Effect.orElseSucceed(
            Effect.map(fs.stat(path), ({ size }) => !ByteSize.isZero(size)),
            () => false,
        );
    return { processes, cpu, write: yield* Effect.findFirst(writes, isWritten) };
});

const describe = (fields: typeof Fields.Type, isOuter: boolean): readonly string[] =>
    Record.toEntries(fields).flatMap(([key, value]) =>
        Match.value(value).pipe(
            Match.when(Match.string, (text) => [`${key} ${ANSWER.token.exec(text)?.groups?.['word'] ?? FORMAT.count(text.length, { one: 'char', other: 'chars' })}`]),
            Match.when(globalThis.Array.isArray, (items) => [`${key} ${FORMAT.count(items.length, { one: 'item', other: 'items' })}`]),
            Match.when(isFields, (inner) => (isOuter ? describe(inner, false).map((field) => `${key}.${field}`) : [`${key} ${FORMAT.count(Record.size(inner), { one: 'key', other: 'keys' })}`])),
            Match.orElse((scalar) => [`${key} ${String(scalar)}`]),
        ),
    );

const summarize = (text: string): readonly string[] => {
    const lines = Array.countBy(text.split('\n'), (line) => line.trim() !== '');
    return Option.firstSomeOf([Option.map(decodeFields(text), (fields) => (Record.isEmptyReadonlyRecord(fields) ? [] : [`fields ${FORMAT.list(describe(fields, true))}`])), Option.map(Option.fromUndefinedOr(ANSWER.token.exec(text)?.groups?.['word']), (word) => [`text ${word}`])]).pipe(
        Option.getOrElse(() => (lines === 0 ? [] : [FORMAT.count(lines, { one: 'line', other: 'lines' })])),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExternalCommand };
