import { Bash } from '@rasm/claude-mods/session/bash';
import { Format } from '@rasm/intl/format';
import { Array, ByteSize, Data, DateTime, Effect, FileSystem, Match, Option, Path, Record, Schema, Struct } from 'effect';
import type { ChildProcess } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const ANSWER = { bytes: ByteSize.mebibytes(4), token: /^\s*(?<word>\S{1,64})\s*$/v } as const;
const MODEL = new Set(['--model', '-m']);
const FORMAT = new Format({ locales: 'en' });

// --- [TYPES] ---------------------------------------------------------------------------

const Fields = Schema.Record(Schema.String, Schema.Json);

class ExternalCommand extends Data.Class<{ readonly label: string; readonly model: Option.Option<string>; readonly cwd: string; readonly files: readonly string[]; readonly process: ChildProcess.StandardCommand }> {
    static readonly read = Effect.fnUntraced(
        function* (source: string, agentId?: string) {
            const shell = yield* Bash.use((bash) => bash.shell(agentId));
            const { script, command } = yield* shell.command(yield* shell.parse(source));
            const wrappers = (yield* script.invocations).filter((call) => call.host._tag === 'Local' && call.contexts.length === 0 && call.runs('exec'));
            const targets = wrappers.flatMap(Struct.get('inner'));
            const [head] = targets;
            const target = wrappers.length === 1 && targets.length === 1 && head?.program._tag === 'External' && head.program.name !== '' ? head : undefined;
            const model = Option.flatMap(Option.fromUndefinedOr(target), (call) => {
                const {
                    words,
                    arguments: { usage, flags },
                } = call;
                const unknown = () =>
                    Option.flatMap(
                        Array.findFirst(flags, ({ spelling }) => MODEL.has(spelling)),
                        ({ word, spelling, values: [attached] }) => attached?.text ?? Option.filter(words[words.indexOf(word) + 1]?.text ?? Option.none(), (text) => word.spells(spelling) && !text.startsWith('-')),
                    );
                return Option.isSome(usage) ? (call.flagValues('--model')[0]?.text ?? Option.none()) : unknown();
            });
            const fields = [...wrappers.flatMap(Struct.get('writes')), ...targets.flatMap(({ words: [, ...args], arguments: { writes } }) => [...writes, ...args.map(Struct.get('field'))])];
            return new ExternalCommand({ label: target?.label ?? source, model, cwd: shell.path.resolve(), files: Array.dedupe(Array.getSomes(fields.map(({ text }) => text)).map((word) => shell.path.resolve(word))), process: command });
        },
        Effect.mapError(({ message }) => message),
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
