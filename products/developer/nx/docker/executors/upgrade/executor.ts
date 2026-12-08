import { join, posix } from 'node:path';
import { parseDockerfileAst, ShellLex } from '@e2b/dockerfile-utils';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Cause, Console, Effect, FileSystem, flow, Number, Option, Order, Record, Schema, String, Struct } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PIN_PATTERN = /^(?<repository>[^@]+):(?<version>v?\d+(?:\.\d+)*)(?<tail>[\w.-]*)$/u;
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

const dockerfile = (file: string) => (text: string) =>
    Effect.try({ try: () => parseDockerfileAst(text), catch: (cause) => new Cause.UnknownError(cause, `${file} does not parse`) }).pipe(
        Effect.map(({ instructions, escapeToken }) => {
            const literal = new ShellLex(escapeToken, { skipUnsetEnv: false });
            const lines = text.split(/(?<=\n)/u);
            const pins = instructions
                .filter(({ name }) => name === 'FROM')
                .flatMap(({ args, startLine, endLine }) =>
                    Array.head(args).pipe(
                        Option.filter((image) => literal.processWord(image) === image),
                        Option.flatMap((image) => Option.map(Array.findFirstIndex(lines.slice(startLine - 1, endLine), String.includes(image)), (index) => ({ value: image, line: startLine + index }))),
                        Option.toArray,
                    ),
                );
            return { lines, pins };
        }),
    );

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
        const parsed = yield* Effect.forEach(
            dockerfiles.map((name) => posix.join(project.data.root, name)),
            (file) =>
                fs.readFileString(join(root, file)).pipe(
                    Effect.flatMap(dockerfile(file)),
                    Effect.map(({ pins }) => ({ file, pins })),
                ),
            { concurrency: 'unbounded' },
        );
        const pins = Array.dedupe([...Record.values(images), ...parsed.flatMap((read) => read.pins.map(Struct.get('value')))]).flatMap((from) =>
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
            Effect.fnUntraced(function* ({ file, pins: stated }) {
                const held = yield* Effect.when(fs.readFileString(join(root, file)).pipe(Effect.flatMap(dockerfile(file))), Effect.succeed(!dryRun && stated.some(({ value }) => moves.has(value))));
                const moving = Option.match(held, { onNone: () => stated, onSome: Struct.get('pins') }).flatMap((pin) => Array.fromNullishOr(moves.get(pin.value)).map((to) => ({ ...pin, to })));
                yield* Effect.forEach(moving, ({ line, value, to }) => Console.log(`${file}:${line} ${value} -> ${to}`), { discard: true });
                yield* held.pipe(
                    Option.filter(() => Array.isReadonlyArrayNonEmpty(moving)),
                    Option.map(({ lines }) => fs.writeFileString(join(root, file), lines.map((source, index) => moving.filter(({ line }) => line === index + 1).reduce((edited, { value, to }) => edited.replace(value, () => to), source)).join(''))),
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
