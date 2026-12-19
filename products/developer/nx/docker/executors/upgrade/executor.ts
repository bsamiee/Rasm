import { join } from 'node:path';
import { parseDockerfileAst, ShellLex } from '@e2b/dockerfile-utils';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, FileSystem, Filter, flow, Number, Option, Order, Record, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFERENCE = /^(?<repository>[^@]+):(?<tag>\w[\w\-.]*)(?<digest>@[^@]+)?$/v;
const NUMERIC_ORDER = Order.make(flow(new Intl.Collator('en', { numeric: true }).compare, Number.sign));

// --- [MODELS] --------------------------------------------------------------------------

const Images = Schema.fromJsonString(Schema.Struct({ nx: Schema.Struct({ metadata: Schema.Struct({ docker: Schema.Struct({ images: Schema.Record(Schema.String, Schema.String) }) }) }) }));

// --- [EDITS] ----------------------------------------------------------------------------

const pins = <P extends { readonly at: string; readonly value: string }>(entries: readonly P[], render: (changed: readonly (P & { readonly to: string })[]) => string) => ({
    values: entries.map(Struct.get('value')),
    edit: (moves: ReadonlyMap<string, string>) => {
        const changed = entries.flatMap((pin) => Array.fromNullishOr(UndefinedOr.map(moves.get(pin.value), (to) => ({ ...pin, to }))));
        return { changed, text: render(changed) };
    },
});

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
                    Effect.map(NxWorkspace.decode(Images, file)(text), ({ nx }) =>
                        pins(
                            Record.collect(nx.metadata.docker.images, (at, value) => ({ at, value })),
                            (changes) =>
                                NxWorkspace.editJson(
                                    text,
                                    changes.map(({ at, to }) => [['nx', 'metadata', 'docker', 'images', at], to] as const),
                                ),
                        ),
                    ),
            })),
            ...dockerfiles.map((file) => ({
                file,
                read: (text: string) =>
                    Effect.try({ try: () => parseDockerfileAst(text), catch: NxError.from({ _tag: 'Undecodable', files: [file] }, file) }).pipe(
                        Effect.map(({ instructions, escapeToken }) => {
                            const literal = new ShellLex(escapeToken, { skipUnsetEnv: false });
                            const starts = Array.scan(text.split(/(?<=\n)/v), 0, (offset, line) => offset + line.length);
                            const entries = Array.filterMap(
                                instructions,
                                Filter.fromPredicateOption(({ name, args, startLine, endLine }) =>
                                    name === 'FROM'
                                        ? Array.head(args).pipe(
                                              Option.filter((image) => literal.processWord(image) === image),
                                              Option.map((value) => ({ value, at: `${startLine}`, offset: text.indexOf(value, starts[startLine - 1]) })),
                                              Option.filter(({ offset }) => offset >= 0 && offset < (starts[endLine] ?? text.length)),
                                          )
                                        : Option.none(),
                                ),
                            );
                            return pins(entries, (changes) => changes.reduceRight((edited, { offset, value, to }) => `${edited.slice(0, offset)}${to}${edited.slice(offset + value.length)}`, text));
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
                const { changed, text } = (yield* fs.readFileString(path).pipe(Effect.flatMap(read))).edit(moves);
                yield* !dryRun && Array.isReadonlyArrayNonEmpty(changed) ? fs.writeFileString(path, text) : Effect.void;
                yield* Effect.forEach(changed, ({ at, value, to }) => Console.log(`${file}:${at} ${value} -> ${to}`), { discard: true });
            }),
            { discard: true },
        );
        yield* Array.isReadonlyArrayNonEmpty(failures) ? Effect.fail(failures) : Effect.void;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeImages };
