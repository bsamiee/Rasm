import { join, posix } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Cause, Console, Effect, FileSystem, flow, Number, Option, Order, Record, Schema, String } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';

// --- [TYPES] ---------------------------------------------------------------------------

interface ImagePin {
    readonly from: string;
    readonly repository: string;
    readonly pattern: string;
}

interface DockerfileToken {
    readonly value: string;
    readonly start: number;
    readonly end: number;
    readonly line: number;
}

interface DockerfileSpan {
    readonly from: string;
    readonly start: number;
    readonly end: number;
    readonly line: number;
}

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
                        docker: Schema.optionalKey(
                            Schema.Struct({
                                images: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
                            }),
                        ),
                    }),
                ),
            }),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseImagePin = (from: string): Option.Option<ImagePin> => {
    const groups = PIN_PATTERN.exec(from)?.groups;
    const repository = groups?.['repository'];
    const version = groups?.['version'];
    if (repository === undefined || version === undefined || repository.length === 0) {
        return Option.none();
    }
    return Option.some({ from, repository, pattern: `${version.replaceAll(/\d+/gu, '[0-9]+')}${groups?.['tail'] ?? ''}`.replaceAll('.', '[.]') });
};

const isDockerfileName = (name: string) => name === 'Dockerfile' || name.startsWith('Dockerfile.');

const parseDockerfilePins = (text: string): readonly DockerfileSpan[] => {
    const rawLines = text.split(/(?<=\n)/u);
    const escapeChar =
        Array.takeWhile(rawLines, (line) => line.trim().startsWith('#'))
            .flatMap((line) => Array.fromNullishOr(ESCAPE_DIRECTIVE.exec(line.trim())?.groups?.['char']))
            .at(0) ?? '\\';
    const trailingEscapes = new RegExp(`${RegExp.escape(escapeChar)}+$`, 'u');
    const starts = Array.scan(rawLines, 0, (sum, raw) => sum + raw.length);
    const { completed, pending } = rawLines.reduce<{ readonly completed: readonly (readonly DockerfileToken[])[]; readonly pending: readonly DockerfileToken[] }>(
        (state, rawLine, index) => {
            const lineBody = rawLine.replace(/\r?\n$/u, '');
            const trimmed = lineBody.trim();
            if (trimmed.length === 0 || trimmed.startsWith('#')) {
                return state;
            }
            const continued = ((trailingEscapes.exec(lineBody.trimEnd())?.[0].length ?? 0) & 1) === 1;
            const segment = continued ? lineBody.slice(0, lineBody.lastIndexOf(escapeChar)) : lineBody;
            const baseOffset = starts[index] ?? 0;
            const tokens = [...segment.matchAll(/\S+/gu)].map((match) => ({
                value: match[0],
                start: baseOffset + match.index,
                end: baseOffset + match.index + match[0].length,
                line: index + 1,
            }));
            const merged = [...state.pending, ...tokens];
            return continued || merged.length === 0 ? { completed: state.completed, pending: merged } : { completed: [...state.completed, merged], pending: [] };
        },
        { completed: [], pending: [] },
    );
    const instructions = pending.length > 0 ? [...completed, pending] : completed;
    return instructions.reduce<{ readonly stages: ReadonlySet<string>; readonly spans: readonly DockerfileSpan[] }>(
        (state, [head, ...rest]) => {
            if (head?.value.toUpperCase() !== 'FROM') {
                return state;
            }
            const imageIndex = rest.findIndex(({ value }) => !value.startsWith('--'));
            const image = imageIndex === -1 ? undefined : rest[imageIndex];
            if (image === undefined) {
                return state;
            }
            const [asKeyword, stage] = rest.slice(imageIndex + 1);
            const lower = image.value.toLowerCase();
            const isStageRef = lower === 'scratch' || state.stages.has(lower) || image.value.includes('$');
            const stages = asKeyword?.value.toUpperCase() === 'AS' && stage !== undefined ? new Set([...state.stages, stage.value.toLowerCase()]) : state.stages;
            const spans = isStageRef ? state.spans : [...state.spans, { from: image.value, start: image.start, end: image.end, line: image.line }];
            return { stages, spans };
        },
        { stages: new Set(), spans: [] },
    ).spans;
};

const findDockerfiles = Effect.fnUntraced(function* (root: string, projectRoot: string) {
    const fs = yield* FileSystem.FileSystem;
    const folder = join(root, projectRoot);
    const entries = yield* fs.readDirectory(folder).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    const files = yield* Effect.filter(
        entries.filter(isDockerfileName).toSorted(),
        (name) =>
            fs.stat(join(folder, name)).pipe(
                Effect.map(({ type }) => type === 'File'),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
            ),
        { concurrency: 'unbounded' },
    );
    return files.map((name) => posix.join(projectRoot, name));
});

const readManifestImages = Effect.fnUntraced(function* (root: string, manifestFile: string) {
    const fs = yield* FileSystem.FileSystem;
    const content = yield* fs.readFileString(join(root, manifestFile)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined));
    if (content === undefined) {
        return {};
    }
    const decoded = yield* Schema.decodeEffect(ManifestImages)(content).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${manifestFile} does not decode`)));
    return decoded.nx?.metadata?.docker?.images ?? {};
});

const applyDockerfileUpgrades = Effect.fnUntraced(function* (root: string, file: string, spans: readonly DockerfileSpan[], dryRun: boolean, resolveTarget: (pin: ImagePin) => Option.Option<string>) {
    const fs = yield* FileSystem.FileSystem;
    const replacements = new Map(
        Array.getSomes(
            spans.map(({ from }) =>
                parseImagePin(from).pipe(
                    Option.flatMap(resolveTarget),
                    Option.map((to) => [from, to] as const),
                ),
            ),
        ),
    );
    if (replacements.size === 0) {
        return;
    }
    const targetText = dryRun ? undefined : yield* fs.readFileString(join(root, file));
    const activeSpans = Array.getSomes((targetText === undefined ? spans : parseDockerfilePins(targetText)).map((span) => Option.map(Option.fromUndefinedOr(replacements.get(span.from)), (to) => ({ ...span, to })))).toSorted((left, right) => left.start - right.start);
    yield* Effect.forEach(activeSpans, ({ line, from, to }) => Console.log(`${file}:${line} ${from} -> ${to}`), { discard: true });
    if (targetText !== undefined && activeSpans.length > 0) {
        const updated = activeSpans.toReversed().reduce((held, { start, end, to }) => `${held.slice(0, start)}${to}${held.slice(end)}`, targetText);
        yield* fs.writeFileString(join(root, file), updated);
    }
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Upgrades image tag pins in nx.metadata.docker.images and Dockerfile FROM instructions via regctl',
    }),
    function* ({ dryRun }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const projectRoot = project.data.root;
        const manifestFile = posix.join(projectRoot, 'package.json');
        const [images, dockerfiles] = yield* Effect.all([readManifestImages(root, manifestFile), findDockerfiles(root, projectRoot)], { concurrency: 'unbounded' });
        const dockerfileContents = yield* Effect.forEach(dockerfiles, (file) => fs.readFileString(join(root, file)).pipe(Effect.map((text) => ({ file, spans: parseDockerfilePins(text) }))), { concurrency: 'unbounded' });
        const imagePins = Array.getSomes(Record.collect(images, (name, from) => Option.map(parseImagePin(from), (pin) => ({ name, ...pin }))));
        const dockerfilePins = dockerfileContents.flatMap(({ spans }) => Array.getSomes(spans.map(({ from }) => parseImagePin(from))));
        const queries = Array.dedupeWith(
            [...imagePins, ...dockerfilePins].map(({ repository, pattern }) => ({ key: `${repository}\0${pattern}`, repository, pattern })),
            (left, right) => left.key === right.key,
        );
        const [resolvedTags, failures] = yield* Effect.partition(queries, ({ key, repository, pattern }) => run(['regctl', 'tag', 'ls', repository, '--include', pattern], { cwd: root }).pipe(Effect.map(({ stdout }) => [key, stdout.split(/\r?\n/u).map(String.trim).filter(String.isNonEmpty)] as const)), {
            concurrency: 16,
        });
        const tagsByQuery = new Map(resolvedTags);
        const resolveTarget = ({ from, repository, pattern }: ImagePin): Option.Option<string> =>
            Option.fromUndefinedOr(tagsByQuery.get(`${repository}\0${pattern}`)).pipe(
                Option.map((listed) => Array.max([from, ...listed.map((tag) => `${repository}:${tag}`)], NUMERIC_ORDER)),
                Option.filter((target) => target !== from),
            );
        const manifestMoves = Array.getSomes(imagePins.map((pin) => Option.map(resolveTarget(pin), (to) => ({ name: pin.name, from: pin.from, to }))));
        yield* Effect.forEach(manifestMoves, ({ name, from, to }) => Console.log(`${name} ${from} -> ${to} in ${manifestFile}`), { discard: true });
        if (!dryRun && manifestMoves.length > 0) {
            const currentText = yield* fs.readFileString(join(root, manifestFile));
            const updatedText = manifestMoves.reduce((held, { name, to }) => applyEdits(held, modify(held, ['nx', 'metadata', 'docker', 'images', name], to, {})), currentText);
            if (updatedText !== currentText) {
                yield* fs.writeFileString(join(root, manifestFile), updatedText);
            }
        }
        yield* Effect.forEach(dockerfileContents, ({ file, spans }) => applyDockerfileUpgrades(root, file, spans, dryRun, resolveTarget), { discard: true });
        if (failures.length > 0) {
            return yield* Effect.fail(failures);
        }
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
