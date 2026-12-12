import { join } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Console, Effect, FileSystem, flow, Number, Option, Order, Record, Schema, Struct } from 'effect';
import { applyEdits, type Edit, modify } from 'jsonc-parser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PIN_PATTERN = /^(?<repository>[^@]+):(?<version>v?\d+(?:\.\d+)*)(?<tail>[\w.-]*)$/u;
const NUMERIC_ORDER = Order.make(flow(new Intl.Collator('en', { numeric: true }).compare, Number.sign));

// --- [MODELS] --------------------------------------------------------------------------

const Images = Schema.fromJsonString(Schema.Struct({ nx: Schema.Struct({ metadata: Schema.Struct({ docker: Schema.Struct({ images: Schema.Record(Schema.String, Schema.String) }) }) }) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({
        manifest: Schema.String.annotate({ description: 'package.json stating nx.metadata.docker.images, relative to the workspace root' }).pipe(Schema.optionalKey),
        dockerfiles: Schema.Array(Schema.String)
            .annotate({ description: 'Dockerfiles whose FROM instructions pin images, relative to the workspace root', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        dryRun: executor.dryRun,
    }).annotate({
        description: 'Upgrades image tag pins in nx.metadata.docker.images and Dockerfile FROM instructions via regctl',
    }),
    function* ({ manifest, dockerfiles, dryRun }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const dockerSources = yield* Array.match(dockerfiles, {
            onEmpty: () => Effect.succeed([]),
            onNonEmpty: Effect.fnUntraced(function* (files) {
                const { parseDockerfileAst, ShellLex } = yield* Effect.promise(() => import('@e2b/dockerfile-utils'));
                return files.map((file) => ({
                    file,
                    pins: (text: string) =>
                        Effect.try({ try: () => parseDockerfileAst(text), catch: (cause) => new Cause.UnknownError(cause, `${file} does not parse`) }).pipe(
                            Effect.map(({ instructions, escapeToken }) => {
                                const literal = new ShellLex(escapeToken, { skipUnsetEnv: false });
                                const starts = Array.scan(text.split(/(?<=\n)/u), 0, (offset, line) => offset + line.length);
                                return instructions
                                    .filter(({ name }) => name === 'FROM')
                                    .flatMap(({ args, startLine, endLine }) =>
                                        Array.head(args).pipe(
                                            Option.filter((image) => literal.processWord(image) === image),
                                            Option.flatMap((image) =>
                                                Option.map(
                                                    Option.liftPredicate(text.indexOf(image, starts[startLine - 1]), (offset) => offset >= 0 && offset < (starts[endLine] ?? text.length)),
                                                    (offset) => ({ value: image, at: `${startLine}`, edit: (to: string): readonly Edit[] => [{ offset, length: image.length, content: to }] }),
                                                ),
                                            ),
                                            Option.toArray,
                                        ),
                                    );
                            }),
                        ),
                }));
            }),
        });
        const sources = [
            ...Array.fromNullishOr(manifest).map((file) => ({
                file,
                pins: (text: string) =>
                    Schema.decodeEffect(Images)(text).pipe(
                        Effect.mapBoth({
                            onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`),
                            onSuccess: ({ nx }) => Record.collect(nx.metadata.docker.images, (name, value) => ({ value, at: name, edit: (to: string): readonly Edit[] => modify(text, ['nx', 'metadata', 'docker', 'images', name], to, {}) })),
                        }),
                    ),
            })),
            ...dockerSources,
        ];
        const read = ({ file, pins }: (typeof sources)[number]) => fs.readFileString(join(root, file)).pipe(Effect.flatMap((text) => Effect.map(pins(text), (stated) => ({ file, text, stated }))));
        const queries = Array.dedupe((yield* Effect.forEach(sources, read, { concurrency: 'unbounded' })).flatMap(({ stated }) => stated.map(Struct.get('value')))).flatMap((from) =>
            Array.fromNullishOr(PIN_PATTERN.exec(from)?.groups).map(({ repository = '', version = '', tail = '' }) => ({ from, repository, tag: `${version}${tail}`, form: new RegExp(`^${`${version.replaceAll(/\d+/gu, '[0-9]+')}${tail}`.replaceAll('.', '[.]')}$`, 'u') })),
        );
        const [moved, failures] = yield* Effect.partition(
            Record.toEntries(Array.groupBy(queries, Struct.get('repository'))),
            ([repository, group]) => Effect.map(run(['regctl', 'tag', 'ls', repository], { cwd: root }), ({ stdout }) => group.map(({ from, tag, form }) => [from, `${repository}:${Array.max([tag, ...stdout.split(/\r?\n/u).filter((listed) => form.test(listed))], NUMERIC_ORDER)}`] as const)),
            { concurrency: 16 },
        );
        const moves = new Map(moved.flat().filter(([from, to]) => from !== to));
        yield* Effect.forEach(
            sources,
            Effect.fnUntraced(function* (source) {
                const { file, text, stated } = yield* read(source);
                const moving = stated.flatMap((pin) => Array.fromNullishOr(moves.get(pin.value)).map((to) => ({ ...pin, to, edits: pin.edit(to) })));
                yield* Effect.forEach(moving, ({ at, value, to }) => Console.log(`${file}:${at} ${value} -> ${to}`), { discard: true });
                if (!dryRun && Array.isReadonlyArrayNonEmpty(moving)) {
                    yield* fs.writeFileString(join(root, file), applyEdits(text, moving.flatMap(Struct.get('edits'))));
                }
            }),
            { discard: true },
        );
        if (Array.isReadonlyArrayNonEmpty(failures)) {
            yield* Effect.fail(failures);
        }
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
