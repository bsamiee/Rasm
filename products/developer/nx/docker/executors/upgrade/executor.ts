import { join } from 'node:path';
import { parseDockerfileAst, ShellLex } from '@e2b/dockerfile-utils';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Console, Effect, FileSystem, Filter, flow, Number, Option, Order, Record, Schema, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const REFERENCE = /^(?<repository>[^@]+):(?<tag>\w[\w\-.]*)(?<digest>@[^@]+)?$/v;
const NUMERIC_ORDER = Order.make(flow(new Intl.Collator('en', { numeric: true }).compare, Number.sign));

// --- [TYPES] ---------------------------------------------------------------------------

const Images = Schema.fromJsonString(Schema.Struct({ nx: Schema.Struct({ metadata: Schema.Struct({ docker: Schema.Struct({ images: Schema.Record(Schema.String, Schema.String) }) }) }) }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const upgradeExecutor = executor(
    Schema.Struct({
        manifest: Schema.String.annotate({ description: 'package.json stating nx.metadata.docker.images, relative to the workspace root' }).pipe(Schema.optionalKey),
        dockerfiles: executor.withDefault(Schema.Array(Schema.String), [], 'Dockerfiles whose FROM instructions pin images, relative to the workspace root'),
        dryRun: executor.dryRun,
    }).annotate({ description: 'Moves image pins in nx.metadata.docker.images and Dockerfile FROM instructions to the newest tag regctl lists in their form, moving a pinned registry digest with its tag' }),
    function* ({ manifest, dockerfiles, dryRun }, { root, parallel }) {
        const fs = yield* FileSystem.FileSystem;
        const regctl = (...words: readonly string[]) => Effect.map(runProcess(['regctl', ...words], { cwd: root }), ({ stdout }) => stdout);
        const sources = [
            ...Array.fromNullishOr(manifest).map((file) => ({
                file,
                pinsOf: (text: string) =>
                    Effect.map(NxWorkspace.decode(Images, file)(text), ({ nx }) => Record.collect(nx.metadata.docker.images, (location, value) => ({ location, value, move: (document: string, to: string) => NxWorkspace.editJson(document, [[['nx', 'metadata', 'docker', 'images', location], to]]) }))),
            })),
            ...dockerfiles.map((file) => ({
                file,
                pinsOf: (text: string) =>
                    Effect.map(Effect.try({ try: () => parseDockerfileAst(text), catch: NxError.undecodable(file) }), ({ instructions, escapeToken }) => {
                        const literal = new ShellLex(escapeToken, { skipUnsetEnv: false });
                        const starts = Array.scan(text.split(/(?<=\n)/v), 0, (offset, line) => offset + line.length);
                        return Array.filterMap(
                            instructions,
                            Filter.fromPredicateOption(({ name, args, startLine, endLine }) =>
                                Array.head(name === 'FROM' ? args : []).pipe(
                                    Option.filter((image) => literal.processWord(image) === image),
                                    Option.map((value) => ({ value, start: text.indexOf(value, starts[startLine - 1]) })),
                                    Option.filter(({ start }) => start >= 0 && start < (starts[endLine] ?? text.length)),
                                    Option.map(({ value, start }) => ({ location: `${startLine}`, value, move: (document: string, to: string) => `${document.slice(0, start)}${to}${document.slice(start + value.length)}` })),
                                ),
                            ),
                        );
                    }),
            })),
        ].map(({ file, pinsOf }) => ({ file, read: Effect.flatMap(fs.readFileString(join(root, file)), (text) => Effect.map(pinsOf(text), (pins) => ({ text, pins }))) }));
        const originals = yield* Effect.forEach(sources, Struct.get('read'), { concurrency: 'unbounded' });
        const [resolved, failures] = yield* Effect.partition(
            Array.dedupe(originals.flatMap(({ pins }) => pins.map(Struct.get('value')))).flatMap((from) => Array.fromNullishOr(REFERENCE.exec(from)?.groups).map(({ repository = '', tag = '', digest }) => ({ from, repository, tag, digest }))),
            Effect.fnUntraced(function* ({ from, repository, tag, digest }) {
                const tags = yield* regctl('tag', 'ls', repository, '--include', tag.split(/\d+/v).map(RegExp.escape).join('[0-9]+'));
                const newest = `${repository}:${Array.max([tag, ...tags.split(/\r?\n/v).filter(String.isNonEmpty)], NUMERIC_ORDER)}`;
                return [from, digest === undefined ? newest : `${newest}@${String.trim(yield* regctl('image', 'digest', newest))}`] as const;
            }),
            { concurrency: parallel },
        );
        const moves = new Map(resolved.filter(([from, to]) => from !== to));
        yield* Effect.forEach(
            moves.size > 0 ? sources : [],
            Effect.fnUntraced(function* ({ file, read }) {
                const { text, pins } = yield* read;
                const movedPins = pins.flatMap((pin) => Array.fromNullishOr(moves.get(pin.value)).map((to) => ({ ...pin, to })));
                yield* dryRun || movedPins.length === 0
                    ? Effect.void
                    : fs.writeFileString(
                          join(root, file),
                          Array.reduceRight(movedPins, text, (document, { move, to }) => move(document, to)),
                      );
                yield* Effect.forEach(movedPins, ({ location, value, to }) => Console.log(`${file}:${location} ${value} -> ${to}`), { discard: true });
            }),
            { discard: true },
        );
        yield* Array.isReadonlyArrayNonEmpty(failures) ? Effect.fail(failures) : Effect.void;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeExecutor };
