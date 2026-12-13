import { join } from 'node:path';
import { parseDockerfileAst, ShellLex } from '@e2b/dockerfile-utils';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, FileSystem, flow, Number, Option, Order, Record, Schema, String, Struct } from 'effect';
import { applyEdits, type Edit, modify } from 'jsonc-parser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFERENCE = /^(?<repository>[^@]+):(?<tag>\w[\w.-]*)(?<digest>@[^@]+)?$/u;
const NUMERIC_ORDER = Order.make(flow(new Intl.Collator('en', { numeric: true }).compare, Number.sign));

// --- [MODELS] --------------------------------------------------------------------------

const Images = Schema.fromJsonString(Schema.Struct({ nx: Schema.Struct({ metadata: Schema.Struct({ docker: Schema.Struct({ images: Schema.Record(Schema.String, Schema.String) }) }) }) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({
        manifest: Schema.String.annotate({ description: 'package.json stating nx.metadata.docker.images, relative to the workspace root' }).pipe(Schema.optionalKey),
        dockerfiles: executor.defaulted(Schema.Array(Schema.String), [], 'Dockerfiles whose FROM instructions pin images, relative to the workspace root'),
        dryRun: executor.dryRun,
    }).annotate({
        description: 'Moves image pins in nx.metadata.docker.images and Dockerfile FROM instructions to the newest tag regctl lists in their form, moving a pinned registry digest with its tag',
    }),
    function* ({ manifest, dockerfiles, dryRun }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const sources = [
            ...Array.fromNullishOr(manifest).map((file) => ({
                file,
                pins: (text: string) => Effect.map(NxWorkspace.decode(Images, file)(text), ({ nx }) => Record.collect(nx.metadata.docker.images, (name, value) => ({ value, at: name, edit: (to: string): readonly Edit[] => modify(text, ['nx', 'metadata', 'docker', 'images', name], to, {}) }))),
            })),
            ...dockerfiles.map((file) => ({
                file,
                pins: (text: string) =>
                    Effect.try({ try: () => parseDockerfileAst(text), catch: NxError.from({ _tag: 'Undecodable', files: [file] }, file) }).pipe(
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
            })),
        ];
        const reads = yield* Effect.forEach(sources, ({ file, pins }) => fs.readFileString(join(root, file)).pipe(Effect.flatMap((text) => Effect.map(pins(text), (stated) => ({ file, text, stated })))), { concurrency: 'unbounded' });
        const pins = Array.dedupe(reads.flatMap(({ stated }) => stated.map(Struct.get('value')))).flatMap((from) =>
            Array.fromNullishOr(REFERENCE.exec(from)?.groups).map(({ repository = '', tag = '', digest }) => ({ from, repository, tag, digested: digest !== undefined })),
        );
        const [moved, failures] = yield* Effect.partition(
            pins,
            ({ from, repository, tag, digested }) => {
                const newest = run(['regctl', 'tag', 'ls', repository, '--include', tag.split(/\d+/u).map(RegExp.escape).join('[0-9]+')], { cwd: root }).pipe(Effect.map(({ stdout }) => `${repository}:${Array.max([tag, ...stdout.split(/\r?\n/u).filter(String.isNonEmpty)], NUMERIC_ORDER)}`));
                return (digested ? newest.pipe(Effect.flatMap((to) => Effect.map(run(['regctl', 'image', 'digest', to], { cwd: root }), ({ stdout }) => `${to}@${String.trim(stdout)}`))) : newest).pipe(Effect.map((to) => [from, to] as const));
            },
            { concurrency: 16 },
        );
        const moves = new Map(moved.filter(([from, to]) => from !== to));
        yield* Effect.forEach(
            reads,
            Effect.fnUntraced(function* ({ file, text, stated }) {
                const moving = stated.flatMap((pin) => Array.fromNullishOr(moves.get(pin.value)).map((to) => ({ ...pin, to, edits: pin.edit(to) })));
                yield* Effect.forEach(moving, ({ at, value, to }) => Console.log(`${file}:${at} ${value} -> ${to}`), { discard: true });
                yield* !dryRun && Array.isReadonlyArrayNonEmpty(moving) ? fs.writeFileString(join(root, file), applyEdits(text, moving.flatMap(Struct.get('edits')))) : Effect.void;
            }),
            { discard: true },
        );
        yield* Array.isReadonlyArrayNonEmpty(failures) ? Effect.fail(failures) : Effect.void;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
