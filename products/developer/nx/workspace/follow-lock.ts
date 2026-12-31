import { mkdtempDisposableSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import process from 'node:process';
import { Array, Option, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Lock = Schema.fromJsonString(
    Schema.Struct({
        root: Schema.String,
        nodes: Schema.Record(Schema.String, Schema.Struct({ inputs: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Array(Schema.String)]))), locked: Schema.optionalKey(Schema.Struct(Struct.Record(['type', 'owner', 'repo', 'rev'], Schema.optionalKey(Schema.String)))) })),
    }),
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const lock = Schema.decodeSync(Lock)(readFileSync('flake.lock', 'utf-8'));
const inputs = lock.nodes[lock.root]?.inputs ?? {};

const resolveNode = (target: string | readonly string[] | undefined): Option.Option<string> =>
    typeof target === 'string' ? Option.some(target) : Option.flatMap(Option.fromUndefinedOr(target), (segments) => Array.reduce(segments, Option.some(lock.root), (current, segment) => Option.flatMap(current, (node) => resolveNode(lock.nodes[node]?.inputs?.[segment]))));

const rules = Record.values(inputs).flatMap((target) => {
    const locked = Option.getOrUndefined(Option.flatMapNullishOr(resolveNode(target), (node) => lock.nodes[node]?.locked));
    return locked?.type === 'github' && locked.owner !== undefined && locked.repo !== undefined && locked.rev !== undefined
        ? [[new RegExp(`^([\\t ]*(?:-[\\t ]+)?uses:[\\t ]*["']?${RegExp.escape(locked.owner)}/${RegExp.escape(locked.repo)}(?:/[^@\\s]+)?@)[0-9a-f]{40}(?=["'\\s]|$)`, 'gimv'), `$1${locked.rev}`] as const]
        : [];
});

process.argv
    .slice(2)
    .values()
    .flatMap((file) => {
        const previous = readFileSync(file, 'utf-8');
        const next = Array.reduce(rules, previous, (text, [pattern, replacement]) => text.replaceAll(pattern, replacement));
        return next === previous ? [] : [{ file, next }];
    })
    .forEach(({ file, next }) => {
        using directory = mkdtempDisposableSync(join(dirname(file), '.follow-lock-'));
        const staged = join(directory.path, 'file');
        writeFileSync(staged, next);
        renameSync(staged, file);
    });
