import { hash } from 'node:crypto';
import { availableParallelism, cpus } from 'node:os';
import { basename, delimiter, dirname, join, relative, sep } from 'node:path';
import process, { arch, platform } from 'node:process';
import { run } from '@rasm/process/child/run';
import { Array, Console, DateTime, Effect, FileSystem, Formatter, Function, Iterable, Number, pipe, Record, Result, Schema, Struct } from 'effect';
import { BenchmarkError } from '#/errors';
import { Policy } from '#/policy';
import { Suite } from '#/suite';

// --- [TYPES] ---------------------------------------------------------------------------

const Report = Schema.Struct({ head: Suite, base: Schema.optionalKey(Suite), comparisons: Policy.Comparison.pipe(Schema.Array, Schema.optionalKey) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeReport = Schema.encodeSync(Report);

const BenchGate = {
    assets: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString).annotate({ description: 'SHA-256 of each file outside Git the benchmarks read, by its path relative to the workspace root' }).pipe(Schema.optionalKey),
    options: <const K extends keyof typeof Policy.thresholds>(defaults: Readonly<Record<K, number>>) => ({
        ...pipe(
            Policy.thresholds,
            Record.map(({ schema, description }) => Schema.optionalKey(schema).annotate({ description })),
            Struct.omit(Struct.keys(defaults)),
        ),
        ...Record.map(defaults, (fallback, name) => pipe(Policy.thresholds[name], ({ schema, description }) => schema.annotate({ description, default: fallback }).pipe(Schema.withDecodingDefaultKey<(typeof Policy.thresholds)[K]['schema']>(Effect.succeed(fallback))))),
    }),
    base: Effect.fnUntraced(function* <E = never, R = never>({
        root,
        ref,
        assets = {},
        prepare,
    }: {
        readonly root: string;
        readonly ref: string;
        readonly assets?: Record.ReadonlyRecord<string, string> | undefined;
        readonly prepare?: ((tree: string, environment: Record.ReadonlyRecord<string, string>) => Effect.Effect<unknown, E, R>) | undefined;
    }) {
        const fs = yield* FileSystem.FileSystem;
        const sha = (yield* run(['git', 'merge-base', '--', 'HEAD', ref], { cwd: root })).stdout.trim();
        const tree = join(yield* fs.realPath(yield* fs.makeTempDirectoryScoped({ prefix: 'bench-base-' })), basename(root));
        yield* Effect.acquireRelease(run(['git', 'worktree', 'add', '--quiet', '--detach', tree, sha], { cwd: root }), () => Effect.orDie(run(['git', 'worktree', 'remove', '--force', tree], { cwd: root })));
        yield* Effect.forEach(
            Record.toEntries(assets),
            Effect.fnUntraced(function* ([path, expected]) {
                const bytes = yield* fs.readFile(join(root, path)).pipe(Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: path }, root, cause))));
                const actual = hash('sha256', bytes);
                yield* actual === expected ? Effect.void : BenchmarkError.of({ _tag: 'Mismatch', field: path, expected, actual }, root);
                yield* fs.makeDirectory(dirname(join(tree, path)), { recursive: true });
                yield* fs.writeFile(join(tree, path), bytes);
            }),
            { discard: true },
        );
        const environment = Record.filterMap(process.env, (value = '') => (!value.includes(delimiter) && `${value}${sep}`.startsWith(`${root}${sep}`) ? Result.succeed(join(tree, relative(root, value))) : Result.failVoid));
        yield* prepare?.(tree, environment) ?? Effect.void;
        return { sha, tree, environment };
    }),
    paired: Effect.fnUntraced(function* <E, R>({ base, head, required, baseCommit }: Readonly<Record<'base' | 'head', (index: number) => Effect.Effect<Suite, E, R>>> & { readonly required: (round: Suite) => number; readonly baseCommit?: string | undefined }) {
        const measure = (pair: number) => (pair % 2 === 0 ? Effect.all([base(pair), head(pair)]) : Effect.map(Effect.all([head(pair), base(pair)]), ([right, left]) => [left, right] as const));
        const first = yield* measure(0);
        const rest = first.every((round) => round.erroredEntries().length === 0) ? yield* Effect.forEach(Iterable.drop(Iterable.makeBy(Function.identity, { length: required(first[1]) }), 1), measure) : [];
        const [baseRounds, headRounds] = Array.unzip(Array.make(first, ...rest));
        const [mergedBase, mergedHead] = yield* Effect.all([Suite.merge(baseRounds), Suite.merge(headRounds)]);
        return { base: baseCommit === undefined ? mergedBase : new Suite({ ...mergedBase, host: { platform, arch, ...mergedBase.host, commit: baseCommit } }), head: mergedHead };
    }),
    open: Effect.fnUntraced(function* (spec: { readonly ecosystem: string; readonly suite: string } & Partial<Record<'gpu' | 'toolchain' | 'artifact', string | undefined>> & ConstructorParameters<typeof Policy>[0]) {
        const { ecosystem, suite, gpu, toolchain, artifact, ...thresholds } = spec;
        const policy = yield* Policy.makeEffect(thresholds).pipe(Effect.mapError(BenchmarkError.from({ _tag: 'Refused', detail: 'benchmark thresholds fall outside their bounds' }, suite)));
        const required = (round: Suite) => policy.required(round);
        const stated = { ...(gpu !== undefined && { gpu }), ...(toolchain !== undefined && { toolchain }) };
        const validate = Effect.fnUntraced(function* (measured: Suite) {
            const cpuModel = cpus()[0]?.model;
            const stamped = new Suite({ ...measured, host: { platform, arch, cpuCores: availableParallelism(), capturedAt: DateTime.formatIso(yield* DateTime.now), ...(cpuModel !== undefined && { cpuModel }), ...stated, ...measured.host } });
            const findings = [
                ...(Array.isReadonlyArrayNonEmpty(stamped.benchmarks) ? [] : ['no benchmark entries']),
                ...(stamped.ecosystem === ecosystem && stamped.suite === suite ? [] : [`expected ${ecosystem}/${suite}, observed ${stamped.ecosystem}/${stamped.suite}`]),
                ...stamped.erroredEntries().map(({ benchmark, message }) => `${benchmark}: ${message}`),
            ];
            return yield* Array.isReadonlyArrayNonEmpty(findings) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'benchmarks errored, skipped or recorded no metrics', findings }, suite)) : Effect.succeed(stamped);
        });
        const report = (contents: typeof Report.Type) =>
            artifact === undefined
                ? Effect.void
                : Effect.gen(function* () {
                      const fs = yield* FileSystem.FileSystem;
                      const folder = dirname(artifact);
                      const name = basename(artifact);
                      yield* fs.makeDirectory(folder, { recursive: true });
                      const staged = join(yield* fs.makeTempDirectoryScoped({ directory: folder, prefix: `.${name}-` }), name);
                      yield* fs.writeFileString(staged, `${Formatter.formatJson(encodeReport(contents), { space: 4 })}\n`);
                      yield* fs.rename(staged, artifact);
                  }).pipe(Effect.scoped);
        const compare = Effect.fnUntraced(function* (baseline: Suite, measured: Suite) {
            const [base, head] = yield* Effect.all([validate(baseline), validate(measured)]);
            const evaluation = policy.evaluateSuite(base, head);
            yield* Effect.forEach(evaluation.comparisons, (row) => Console.log(Policy.formatComparison(row)), { discard: true });
            yield* Effect.forEach(evaluation.added, (added) => Console.log(`${added}: ${base.host?.commit ?? 'the base'} measures no such case`), { discard: true });
            yield* report({ head, base, comparisons: evaluation.comparisons });
            return yield* Policy.accept(evaluation, suite);
        });
        return {
            required,
            compare,
            publish: (measured: Suite) => Effect.tap(validate(measured), (head) => report({ head })),
            paired: <E, R>({ minimum, ...sides }: Omit<Parameters<typeof BenchGate.paired<E, R>>[0], 'required'> & { readonly minimum?: number | undefined }) =>
                BenchGate.paired({ ...sides, required: minimum === undefined ? required : (round) => Number.max(minimum, required(round)) }).pipe(Effect.flatMap(({ base, head }) => compare(base, head))),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchGate };
