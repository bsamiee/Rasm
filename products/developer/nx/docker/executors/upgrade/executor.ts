import { join } from 'node:path';
import { parseDockerfileAst, ShellLex } from '@e2b/dockerfile-utils';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, FileSystem, flow, Number, Option, Order, Record, Schema, String, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFERENCE = /^(?<repository>[^@]+):(?<tag>\w[\w\-.]*)(?<digest>@[^@]+)?$/v;
const NUMERIC_ORDER = Order.make(flow(new Intl.Collator('en', { numeric: true }).compare, Number.sign));

// --- [MODELS] --------------------------------------------------------------------------

const Images = Schema.fromJsonString(Schema.Struct({ nx: Schema.Struct({ metadata: Schema.Struct({ docker: Schema.Struct({ images: Schema.Record(Schema.String, Schema.String) }) }) }) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgradeImages = executor(
    Schema.Struct({
        manifest: Schema.String.annotate({ description: 'package.json stating nx.metadata.docker.images, relative to the workspace root' }).pipe(Schema.optionalKey),
        dockerfiles: executor.defaulted(Schema.Array(Schema.String), [], 'Dockerfiles whose FROM instructions pin images, relative to the workspace root'),
        dryRun: executor.dryRun,
    }).annotate({ description: 'Moves image pins in nx.metadata.docker.images and Dockerfile FROM instructions to the newest tag regctl lists in their form, moving a pinned registry digest with its tag' }),
    function* ({ manifest, dockerfiles, dryRun }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const sources = [
            ...Array.fromNullishOr(manifest).map((file) => ({
                file,
                read: (text: string) =>
                    Effect.map(NxWorkspace.decode(Images, file)(text), ({ nx }) => {
                        const entries = Record.collect(nx.metadata.docker.images, (at, value) => ({ at, value }));
                        return {
                            values: entries.map(Struct.get('value')),
                            apply: (moves: ReadonlyMap<string, string>) => {
                                const moving = entries.flatMap((pin) => Array.fromNullishOr(moves.get(pin.value)).map((to) => ({ ...pin, to })));
                                return {
                                    moving,
                                    next: NxWorkspace.editJson(
                                        text,
                                        moving.map(({ at, to }) => [['nx', 'metadata', 'docker', 'images', at], to] as const),
                                    ),
                                };
                            },
                        };
                    }),
            })),
            ...dockerfiles.map((file) => ({
                file,
                read: (text: string) =>
                    Effect.try({ try: () => parseDockerfileAst(text), catch: NxError.from({ _tag: 'Undecodable', files: [file] }, file) }).pipe(
                        Effect.map(({ instructions, escapeToken }) => {
                            const literal = new ShellLex(escapeToken, { skipUnsetEnv: false });
                            const starts = Array.scan(text.split(/(?<=\n)/v), 0, (offset, line) => offset + line.length);
                            const entries = instructions
                                .filter(({ name }) => name === 'FROM')
                                .flatMap(({ args, startLine, endLine }) =>
                                    Array.head(args).pipe(
                                        Option.filter((image) => literal.processWord(image) === image),
                                        Option.flatMap((image) =>
                                            Option.map(
                                                Option.liftPredicate(text.indexOf(image, starts[startLine - 1]), (offset) => offset >= 0 && offset < (starts[endLine] ?? text.length)),
                                                (offset) => ({ value: image, at: `${startLine}`, offset }),
                                            ),
                                        ),
                                        Option.toArray,
                                    ),
                                );
                            return {
                                values: entries.map(Struct.get('value')),
                                apply: (moves: ReadonlyMap<string, string>) => {
                                    const moving = entries.flatMap((pin) => Array.fromNullishOr(moves.get(pin.value)).map((to) => ({ ...pin, to })));
                                    return { moving, next: Array.reduce(moving.toSorted(Order.flip(Order.mapInput(Order.Number, Struct.get('offset')))), text, (edited, { offset, value, to }) => `${edited.slice(0, offset)}${to}${edited.slice(offset + value.length)}`) };
                                },
                            };
                        }),
                    ),
            })),
        ];
        const originals = yield* Effect.forEach(sources, ({ file, read }) => fs.readFileString(join(root, file)).pipe(Effect.flatMap(read)), { concurrency: 'unbounded' });
        const images = Array.dedupe(originals.flatMap(Struct.get('values'))).flatMap((from) => Array.fromNullishOr(REFERENCE.exec(from)?.groups).map(({ repository = '', tag = '', digest }) => ({ from, repository, tag, digested: digest !== undefined })));
        const [moved, failures] = yield* Effect.partition(
            images,
            ({ from, repository, tag, digested }) => {
                const newest = run(['regctl', 'tag', 'ls', repository, '--include', tag.split(/\d+/v).map(RegExp.escape).join('[0-9]+')], { cwd: root }).pipe(Effect.map(({ stdout }) => `${repository}:${Array.max([tag, ...stdout.split(/\r?\n/v).filter(String.isNonEmpty)], NUMERIC_ORDER)}`));
                return (digested ? newest.pipe(Effect.flatMap((to) => Effect.map(run(['regctl', 'image', 'digest', to], { cwd: root }), ({ stdout }) => `${to}@${String.trim(stdout)}`))) : newest).pipe(Effect.map((to) => [from, to] as const));
            },
            { concurrency: 16 },
        );
        const moves = new Map(moved.filter(([from, to]) => from !== to));
        yield* Effect.forEach(
            moves.size > 0 ? sources : [],
            Effect.fnUntraced(function* ({ file, read }) {
                const path = join(root, file);
                const { moving, next } = (yield* fs.readFileString(path).pipe(Effect.flatMap(read))).apply(moves);
                yield* !dryRun && Array.isReadonlyArrayNonEmpty(moving) ? fs.writeFileString(path, next) : Effect.void;
                yield* Effect.forEach(moving, ({ at, value, to }) => Console.log(`${file}:${at} ${value} -> ${to}`), { discard: true });
            }),
            { discard: true },
        );
        yield* Array.isReadonlyArrayNonEmpty(failures) ? Effect.fail(failures) : Effect.void;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeImages };
