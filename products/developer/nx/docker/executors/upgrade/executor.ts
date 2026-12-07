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

const parseImagePin = (from: string): Option.Option<ImagePin> =>
    Option.fromNullishOr(PIN_PATTERN.exec(from)?.groups).pipe(
        Option.flatMap(({ repository, version, tail = '' }) => (repository !== undefined && String.isNonEmpty(repository) && version !== undefined ? Option.some({ from, repository, pattern: `${version.replaceAll(/\d+/gu, '[0-9]+')}${tail}`.replaceAll('.', '[.]') }) : Option.none())),
    );

const isDockerfile = (name: string) => /^Dockerfile(?:\.|$)/u.test(name);

const parseDockerfilePins = (text: string): readonly DockerfileToken[] => {
    const rawLines = text.split(/(?<=\n)/u);
    const escapeChar =
        Array.takeWhile(rawLines, (line) => line.trim().startsWith('#'))
            .flatMap((line) => Array.fromNullishOr(ESCAPE_DIRECTIVE.exec(line.trim())?.groups?.['char']))
            .at(0) ?? '\\';
    const trailingEscapes = new RegExp(`${RegExp.escape(escapeChar)}+$`, 'u');
    const starts = Array.scan(rawLines, 0, (sum, raw) => sum + raw.length);
    const consumeLine = (state: { readonly completed: readonly (readonly DockerfileToken[])[]; readonly pending: readonly DockerfileToken[] }, lineBody: string, baseOffset: number, line: number) => {
        const continued = ((trailingEscapes.exec(lineBody.trimEnd())?.[0].length ?? 0) & 1) === 1;
        const segment = continued ? lineBody.slice(0, lineBody.lastIndexOf(escapeChar)) : lineBody;
        const tokens = [...segment.matchAll(/\S+/gu)].map((match) => ({ value: match[0], start: baseOffset + match.index, end: baseOffset + match.index + match[0].length, line }));
        const merged = [...state.pending, ...tokens];
        return continued || merged.length === 0 ? { completed: state.completed, pending: merged } : { completed: [...state.completed, merged], pending: [] };
    };
    const { completed, pending } = rawLines.reduce<{ readonly completed: readonly (readonly DockerfileToken[])[]; readonly pending: readonly DockerfileToken[] }>(
        (state, rawLine, index) => {
            const lineBody = rawLine.replace(/\r?\n$/u, '');
            const trimmed = lineBody.trim();
            return trimmed.length === 0 || trimmed.startsWith('#') ? state : consumeLine(state, lineBody, starts[index] ?? 0, index + 1);
        },
        { completed: [], pending: [] },
    );
    const instructions = pending.length > 0 ? [...completed, pending] : completed;
    return instructions.reduce<{ readonly stages: ReadonlySet<string>; readonly spans: readonly DockerfileToken[] }>(
        (state, [head, ...rest]) => {
            const matched = head?.value.toUpperCase() === 'FROM' ? Array.findFirst(rest.entries(), ([, { value }]) => !value.startsWith('--')) : Option.none();
            return Option.match(matched, {
                onNone: () => state,
                onSome: ([imageIndex, image]) => {
                    const [asKeyword, stage] = rest.slice(imageIndex + 1);
                    const lower = image.value.toLowerCase();
                    const isStageRef = lower === 'scratch' || state.stages.has(lower) || image.value.includes('$');
                    const stages = asKeyword?.value.toUpperCase() === 'AS' && stage !== undefined ? new Set([...state.stages, stage.value.toLowerCase()]) : state.stages;
                    return { stages, spans: isStageRef ? state.spans : [...state.spans, image] };
                },
            });
        },
        { stages: new Set(), spans: [] },
    ).spans;
};

const findDockerfiles = Effect.fnUntraced(function* (root: string, projectRoot: string) {
    const fs = yield* FileSystem.FileSystem;
    const folder = join(root, projectRoot);
    const entries = yield* fs.readDirectory(folder).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    const files = yield* Effect.filter(
        entries.filter(isDockerfile).toSorted(),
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
    const content = yield* fs.readFileString(join(root, manifestFile)).pipe(
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
    );
    return yield* Option.match(content, {
        onNone: () => Effect.succeed<Record.ReadonlyRecord<string, string>>({}),
        onSome: (text) =>
            Schema.decodeEffect(ManifestImages)(text).pipe(
                Effect.mapBoth({
                    onFailure: (cause) => new Cause.UnknownError(cause, `${manifestFile} does not decode`),
                    onSuccess: (decoded) => decoded.nx?.metadata?.docker?.images ?? {},
                }),
            ),
    });
});

const applyDockerfileUpgrades = Effect.fnUntraced(function* (root: string, file: string, spans: readonly DockerfileToken[], dryRun: boolean, resolveTarget: (pin: ImagePin) => Option.Option<string>) {
    const fs = yield* FileSystem.FileSystem;
    const replacements = new Map(
        Array.getSomes(
            spans.map(({ value: from }) =>
                parseImagePin(from).pipe(
                    Option.flatMap(resolveTarget),
                    Option.map((to) => [from, to] as const),
                ),
            ),
        ),
    );
    const toActive = (span: DockerfileToken) => Option.map(Option.fromUndefinedOr(replacements.get(span.value)), (to) => ({ ...span, to }));
    const apply = Effect.fnUntraced(function* () {
        const targetText = yield* dryRun ? Effect.succeedNone : fs.readFileString(join(root, file)).pipe(Effect.asSome);
        const activeSpans = Array.getSomes(Option.match(targetText, { onNone: () => spans, onSome: parseDockerfilePins }).map(toActive)).toSorted((left, right) => left.start - right.start);
        yield* Effect.forEach(activeSpans, ({ line, value: from, to }) => Console.log(`${file}:${line} ${from} -> ${to}`), { discard: true });
        yield* targetText.pipe(
            Option.filter(() => activeSpans.length > 0),
            Option.match({
                onNone: () => Effect.void,
                onSome: (text) =>
                    fs.writeFileString(
                        join(root, file),
                        activeSpans.toReversed().reduce((held, { start, end, to }) => `${held.slice(0, start)}${to}${held.slice(end)}`, text),
                    ),
            }),
        );
    });
    yield* replacements.size === 0 ? Effect.void : apply();
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgradeDocker = executor(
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
        const dockerfilePins = dockerfileContents.flatMap(({ spans }) => Array.getSomes(spans.map(({ value }) => parseImagePin(value))));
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
        const writeManifest = Effect.fnUntraced(function* () {
            const currentText = yield* fs.readFileString(join(root, manifestFile));
            const updatedText = manifestMoves.reduce((held, { name, to }) => applyEdits(held, modify(held, ['nx', 'metadata', 'docker', 'images', name], to, {})), currentText);
            yield* updatedText === currentText ? Effect.void : fs.writeFileString(join(root, manifestFile), updatedText);
        });
        yield* !dryRun && manifestMoves.length > 0 ? writeManifest() : Effect.void;
        yield* Effect.forEach(dockerfileContents, ({ file, spans }) => applyDockerfileUpgrades(root, file, spans, dryRun, resolveTarget), { discard: true });
        yield* failures.length === 0 ? Effect.void : Effect.fail(failures);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeDocker };
