import { basename, dirname, extname, join, posix } from 'node:path';
import { escapeGlob, type ExecutorContext, getOutputsForTargetAndConfiguration, normalizePath } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { below } from '@rasm/nx/inference';
import { executor, spawned } from '@rasm/nx/runtime';
import { Array, Effect, FileSystem, Glob, Option, Schema, UndefinedOr } from 'effect';
import { getFilesForOutputsBatch } from 'nx/src/native';
import { expectedOutputs } from '#/programs';

// --- [MODELS] --------------------------------------------------------------------------

const Pack = Schema.Struct({
    argv: Schema.NonEmptyArray(Schema.String).annotate({ description: "Pack command of the workspace's package manager with its arguments, run in the project folder" }),
    compiler: Schema.optionalKey(Schema.String).annotate({ description: 'Native TypeScript compiler package used to distinguish retired compiler outputs from files the pnpm tarball still needs' }),
    outputPath: Schema.optionalKey(Schema.String).annotate({ description: 'Folder, relative to the workspace root, the tarball goes to, made before the pack runs' }),
}).annotate({
    title: 'Pack',
    description: "Packs the project into one tarball with its package manager's pack command, making the outputPath folder first, as npm pack refuses a --pack-destination folder that does not exist",
});

const SourceMap = Schema.fromJsonString(Schema.Struct({ version: Schema.Literal(3), file: Schema.String, mappings: Schema.String, sources: Schema.Tuple([Schema.String]), sourceRoot: Schema.optionalKey(Schema.String) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const retired = Effect.fnUntraced(function* (compiler: string, project: string, { root, projectGraph }: ExecutorContext) {
    const node = yield* Effect.fromNullishOr(projectGraph.nodes[project]);
    const build = node.data.targets?.['build--tsc'];
    if (build?.executor !== 'nx:run-commands') {
        return [];
    }
    const outputs = getOutputsForTargetAndConfiguration({ project, target: 'build--tsc' }, {}, node);
    const [placed = []] = getFilesForOutputsBatch(root, [outputs]);
    const scripts = placed.filter((at) => /\.(?:[cm]?js|jsx|d\.[cm]?ts)$/u.test(at) && below(node.data.root)(at));
    const fs = yield* FileSystem.FileSystem;
    const orphaned = yield* Effect.forEach(
        scripts,
        Effect.fnUntraced(function* (at) {
            const map = `${at}.map`;
            const record = yield* fs.readFileString(join(root, map)).pipe(
                Effect.flatMap(Schema.decodeEffect(SourceMap)),
                Effect.asSome,
                Effect.catchTag('SchemaError', () => Effect.succeedNone),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
            );
            if (Option.isNone(record)) {
                return [];
            }
            const {
                file,
                sources: [from],
                sourceRoot = '',
            } = record.value;
            const source = normalizePath(join(dirname(at), sourceRoot, from));
            if (file !== basename(at) || !below(node.data.root)(source) || !/\.(?:[cm]?ts|tsx)$/u.test(source) || basename(source, extname(source)) !== basename(at).replace(/\.(?:d\.[cm]?ts|[cm]?js|jsx)$/u, '')) {
                return [];
            }
            if (yield* fs.exists(join(root, source))) {
                return [];
            }
            const script = yield* fs.readFileString(join(root, at));
            if (!script.trimEnd().endsWith(`//# sourceMappingURL=${encodeURI(basename(map))}`)) {
                return [];
            }
            const declaration = at.replace(/\.(?:(?<kind>[cm])?js|jsx)$/u, (_, kind = '') => `.d.${kind}ts`);
            return [at, map, ...[declaration].filter((path) => path !== at && placed.includes(path))];
        }),
        { concurrency: 16 },
    );
    const candidates = Array.dedupe(orphaned.flat());
    if (Array.isReadonlyArrayEmpty(candidates)) {
        return [];
    }
    const nodes = Object.values(projectGraph.nodes);
    const current = yield* expectedOutputs(
        root,
        compiler,
        nodes.map(({ data }) => data.root),
        node.data.root,
    );
    const otherOutputs = nodes.flatMap((producer) =>
        Object.entries(producer.data.targets ?? {}).flatMap(([target, { outputs: declared }]) => (declared === undefined || (producer.name === project && target === 'build--tsc') ? [] : [getOutputsForTargetAndConfiguration({ project: producer.name, target }, {}, producer)])),
    );
    const tracked = yield* Effect.promise(() => globWithWorkspaceContext(root, candidates.map(escapeGlob)));
    const shared = new Set([...tracked, ...getFilesForOutputsBatch(root, otherOutputs).flat()]);
    return candidates.filter((at) => !current.has(at) && !shared.has(at)).map((at) => posix.relative(node.data.root, at));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Pack, function* ({ argv, compiler, outputPath }, context) {
    const fs = yield* FileSystem.FileSystem;
    const project = yield* Effect.fromNullishOr(context.projectName);
    const { root } = (yield* Effect.fromNullishOr(context.projectGraph.nodes[project])).data;
    yield* UndefinedOr.match(outputPath, { onUndefined: () => Effect.void, onDefined: (at) => fs.makeDirectory(join(context.root, at), { recursive: true }) });
    const cwd = join(context.root, root);
    const exclusions = yield* compiler !== undefined && argv[0] === 'pnpm' && argv[1] === 'pack' ? retired(compiler, project, context) : Effect.succeed([]);
    const packaged = yield* Array.match(exclusions, {
        onEmpty: () => Effect.succeed(argv),
        onNonEmpty: Effect.fnUntraced(function* (files) {
            const staging = yield* fs.makeTempDirectoryScoped();
            const archive = join(staging, 'original.tgz');
            yield* spawned(['pnpm', 'pack', '--out', archive], { cwd, stderr: 'inherit' });
            yield* spawned(['tar', '-xf', archive, '-C', staging, ...files.map((at) => `--exclude=${Glob.escape(posix.join('package', at))}`)]);
            return Array.append(argv, join(staging, 'package'));
        }),
    });
    yield* spawned(packaged, { cwd, stdout: 'inherit', stderr: 'inherit' });
    return { success: true };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Pack };
