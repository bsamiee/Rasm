import { join, posix } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Cause, Console, Effect, FileSystem, flow, Number, Option, Order, Record, Schema, String, Struct } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PIN_PATTERN = /^(?<repository>[^@]+):(?<version>v?\d+(?:\.\d+)*)(?<tail>[\w.-]*)$/u;
const ESCAPE_DIRECTIVE = /^#\s*escape\s*=\s*(?<char>[\\`])\s*$/iu;
const NUMERIC_ORDER = Order.make(flow(new Intl.Collator('en', { numeric: true }).compare, Number.sign));

// --- [MODELS] --------------------------------------------------------------------------

const ManifestImages = Schema.fromJsonString(
    Schema.Struct({
        nx: Schema.optionalKey(
            Schema.Struct({
                metadata: Schema.optionalKey(
                    Schema.Struct({
                        docker: Schema.optionalKey(Schema.Struct({ images: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)) })),
                    }),
                ),
            }),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseDockerfilePins = (text: string) => {
    const lines = text.split(/(?<=\n)/u);
    const escape =
        Array.takeWhile(lines, (line) => line.trim().startsWith('#'))
            .flatMap((line) => Array.fromNullishOr(ESCAPE_DIRECTIVE.exec(line.trim())?.groups?.['char']))
            .at(0) ?? '\\';
    const trailing = new RegExp(`${RegExp.escape(escape)}+$`, 'u');
    const masked = lines
        .map((raw) => {
            const body = raw.replace(/\r?\n$/u, '');
            const end = ((trailing.exec(body.trimEnd())?.[0].length ?? 0) & 1) === 1 ? body.lastIndexOf(escape) : raw.length;
            return raw.slice(0, /^\s*(?:#|$)/u.test(body) ? 0 : end).padEnd(raw.length);
        })
        .join('');
    return [...masked.matchAll(/[^\n]+/gu)]
        .map((instruction) => ({ offset: instruction.index, words: [...instruction[0].matchAll(/\S+/gu)] }))
        .filter(({ words }) => words[0]?.[0].toUpperCase() === 'FROM')
        .flatMap(({ offset, words }) =>
            Array.fromNullishOr(words.slice(1).find((word) => !word[0].startsWith('--')))
                .filter((word) => !word[0].includes('$'))
                .map((word) => ({ value: word[0], start: offset + word.index, end: offset + word.index + word[0].length, line: text.slice(0, offset + word.index).split('\n').length })),
        );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgradeDocker = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Upgrades image tag pins in nx.metadata.docker.images and Dockerfile FROM instructions via regctl',
    }),
    function* ({ dryRun }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const folder = join(root, project.data.root);
        const manifestFile = posix.join(project.data.root, 'package.json');
        const [images, names] = yield* Effect.all(
            [
                fs.readFileString(join(root, manifestFile)).pipe(
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('{}')),
                    Effect.flatMap((text) => Effect.mapError(Schema.decodeEffect(ManifestImages)(text), (cause) => new Cause.UnknownError(cause, `${manifestFile} does not decode`))),
                    Effect.map((decoded) => decoded.nx?.metadata?.docker?.images ?? Record.empty<string, string>()),
                ),
                fs.readDirectory(folder).pipe(
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
                    Effect.map((listed) => listed.filter((name) => /^Dockerfile(?:\.|$)/u.test(name)).toSorted()),
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const dockerfiles = yield* Effect.filter(
            names,
            (name) =>
                fs.stat(join(folder, name)).pipe(
                    Effect.map(({ type }) => type === 'File'),
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
                ),
            { concurrency: 'unbounded' },
        );
        const parsed = yield* Effect.forEach(dockerfiles, (name) => Effect.map(fs.readFileString(join(folder, name)), (text) => ({ file: posix.join(project.data.root, name), spans: parseDockerfilePins(text) })), { concurrency: 'unbounded' });
        const pins = Array.dedupe([...Record.values(images), ...parsed.flatMap(({ spans }) => spans.map(Struct.get('value')))]).flatMap((from) =>
            Array.fromNullishOr(PIN_PATTERN.exec(from)?.groups).map(({ repository = '', version = '', tail = '' }) => ({ from, repository, pattern: `${version.replaceAll(/\d+/gu, '[0-9]+')}${tail}`.replaceAll('.', '[.]') })),
        );
        const [moved, failures] = yield* Effect.partition(
            Record.values(Array.groupBy(pins, ({ repository, pattern }) => `${repository} ${pattern}`)),
            (group) => {
                const { repository, pattern } = Array.headNonEmpty(group);
                return run(['regctl', 'tag', 'ls', repository, '--include', pattern], { cwd: root }).pipe(
                    Effect.map(({ stdout }) =>
                        stdout
                            .split(/\r?\n/u)
                            .map(String.trim)
                            .filter(String.isNonEmpty)
                            .map((tag) => `${repository}:${tag}`),
                    ),
                    Effect.map((listed) => group.map(({ from }) => [from, Array.max([from, ...listed], NUMERIC_ORDER)] as const)),
                );
            },
            { concurrency: 16 },
        );
        const moves = new Map(moved.flat().filter(([from, to]) => from !== to));
        const manifestMoves = Record.toEntries(images).flatMap(([name, from]) => Array.fromNullishOr(moves.get(from)).map((to) => ({ name, from, to })));
        yield* Effect.forEach(manifestMoves, ({ name, from, to }) => Console.log(`${name} ${from} -> ${to} in ${manifestFile}`), { discard: true });
        const manifestText = yield* Effect.when(fs.readFileString(join(root, manifestFile)), Effect.succeed(!dryRun && Array.isReadonlyArrayNonEmpty(manifestMoves)));
        yield* manifestText.pipe(
            Option.map((text) =>
                fs.writeFileString(
                    join(root, manifestFile),
                    manifestMoves.reduce((held, { name, to }) => applyEdits(held, modify(held, ['nx', 'metadata', 'docker', 'images', name], to, {})), text),
                ),
            ),
            Effect.transposeOption,
        );
        yield* Effect.forEach(
            parsed,
            Effect.fnUntraced(function* ({ file, spans }) {
                const text = yield* Effect.when(fs.readFileString(join(root, file)), Effect.succeed(!dryRun && spans.some(({ value }) => moves.has(value))));
                const moving = Option.match(text, { onNone: () => spans, onSome: parseDockerfilePins }).flatMap((span) => Array.fromNullishOr(moves.get(span.value)).map((to) => ({ ...span, to })));
                yield* Effect.forEach(moving, ({ line, value, to }) => Console.log(`${file}:${line} ${value} -> ${to}`), { discard: true });
                yield* text.pipe(
                    Option.filter(() => Array.isReadonlyArrayNonEmpty(moving)),
                    Option.map((held) =>
                        fs.writeFileString(
                            join(root, file),
                            moving.toReversed().reduce((edited, { start, end, to }) => `${edited.slice(0, start)}${to}${edited.slice(end)}`, held),
                        ),
                    ),
                    Effect.transposeOption,
                );
            }),
            { discard: true },
        );
        yield* Effect.when(Effect.fail(failures), Effect.succeed(Array.isReadonlyArrayNonEmpty(failures)));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeDocker };
