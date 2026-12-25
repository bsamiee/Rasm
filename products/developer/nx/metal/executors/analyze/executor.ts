import { relative, resolve } from 'node:path';
import { stderr } from 'node:process';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, Graph, Predicate, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const SEARCH_FLAGS = ['-I', '-isystem', '-F'] as const;
const DEFINITION = /^define [^@]*@(?<name>"[^"]+"|[\w$.]+)\([^\n]* !dbg (?<scope>!\d+) [\s\S]+?^\}/gmv;
const CALL = /\bcall\b[^\n@]*@(?<name>"[^"]+"|[\w$.]+)\(/gv;
const SUBPROGRAM = /^(?<scope>!\d+) = distinct !DISubprogram\([^\n]*? file: (?<file>!\d+), line: (?<line>\d+)/gmv;
const SOURCE = /^(?<file>!\d+) = !DIFile\(filename: "(?<path>[^"]+)"/gmv;
const DIAGNOSTIC_SPLIT = /(?<!^In file included from [^\n\r\u{2028}\u{2029}]*(?:\r\n|[\n\r\u{2028}\u{2029}]))(?=^(?:In file included from |[^\n\r\u{2028}\u{2029}]+:\d+:\d+: (?:fatal )?(?:error|warning): |\d+ (?:error|warning)s? generated\.$))/mv;

// --- [TYPES] ---------------------------------------------------------------------------

const Group = Schema.Struct({
    units: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Workspace-relative .metal translation units to compile and analyze' }),
    includes: executor.withDefault(Schema.Array(Schema.String), [], 'Workspace-relative include search directories passed as -I'),
    pkgConfig: executor.withDefault(Schema.Array(Schema.NonEmptyString), [], 'pkg-config modules supplying system header and framework search paths'),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const analyzeExecutor = executor(
    Schema.Struct({ config: Schema.NonEmptyString.annotate({ description: 'Metal compiler and static analyzer configuration file relative to the workspace root' }), groups: Schema.NonEmptyArray(Group).annotate({ description: 'Shader translation unit groups analyzed with their include paths' }) }).annotate({
        description: 'Runs Metal static analysis and LLVM AIR recursion checks over shader groups',
    }),
    function* ({ config, groups }, { root, project, parallel }) {
        const packageOptions = Effect.fnUntraced(function* (name: string) {
            const { stdout } = yield* runProcess(['pkg-config', '--cflags', name], { cwd: root });
            const flags = (yield* Effect.fromResult(CommandLine.template(Object.assign([stdout], { raw: [stdout] })))).filter(Predicate.isString);
            const options = flags.flatMap((flag, index) => {
                const prefix = SEARCH_FLAGS.find((option) => flag.startsWith(option));
                return prefix === undefined ? [] : Array.fromNullishOr(flag === prefix ? flags[index + 1] : flag.slice(prefix.length)).map((path) => `${prefix === '-F' ? prefix : '-isystem'}${path}`);
            });
            return [name, options] as const;
        });
        const packages = new Map(yield* Effect.forEach(Array.dedupe(groups.flatMap(Struct.get('pkgConfig'))), packageOptions, { concurrency: parallel }));
        const tasks = groups.flatMap(({ units, includes, pkgConfig }) => {
            const search = Array.dedupe([...includes.map((folder) => `-I${folder}`), ...pkgConfig.flatMap((name) => packages.get(name) ?? [])]);
            const compile = (...args: readonly string[]) => runProcess(['xcrun', '--sdk', 'macosx', 'metal', '--config', config, ...search, '-x', 'metal', ...args], { cwd: root });
            return units.flatMap((unit) => [
                compile('--analyze', unit).pipe(Effect.map((analyzed) => ({ diagnostics: analyzed.stderr, passed: true }))),
                compile('-S', '-emit-llvm', '-gline-tables-only', '-o', '-', unit).pipe(
                    Effect.map((compiled) => {
                        const matchGroups = (pattern: RegExp) => [...compiled.stdout.matchAll(pattern)].map((match) => match.groups ?? {});
                        const sources = new Map(matchGroups(SOURCE).map(({ file, path = '' }) => [file, relative(root, resolve(root, path))]));
                        const places = new Map(matchGroups(SUBPROGRAM).map(({ scope, file, line }) => [scope, `${sources.get(file)}:${line}`]));
                        const functions = [...compiled.stdout.matchAll(DEFINITION)].map(([body, name, scope]) => ({ name, place: places.get(scope), calls: new Set([...body.matchAll(CALL)].map(([, callee]) => callee)) }));
                        const indices = new Map(functions.map(({ name }, index) => [name, index]));
                        const calls = functions.flatMap((caller, source) => [...caller.calls].flatMap((callee) => Array.fromNullishOr(indices.get(callee)).map((target) => ({ source, target }))));
                        const graph = Graph.fromSnapshot({ type: 'directed', nodes: functions.map((data, index) => ({ index, data })), edges: calls.map((edge, index) => ({ ...edge, data: undefined, index })) });
                        const recursive = Graph.stronglyConnectedComponents(graph)
                            .filter(([first, ...rest]) => first !== undefined && (rest.length > 0 || Graph.hasEdge(graph, first, first)))
                            .map(([first = 0]) => `${functions[first]?.place}:1: error: recursion survives compilation of ${unit} and can exceed maxCallStackDepth. Return a scalar or vector from the fold or move the final transformation into its terminal branch.\n`);
                        return { diagnostics: [compiled.stderr, ...recursive].join(''), passed: recursive.length === 0 };
                    }),
                ),
            ]);
        });
        const reports = yield* Effect.forEach(
            tasks,
            Effect.catchTag('ProcessError', (error) => Effect.succeed({ diagnostics: error.stderr || `${error.message}\n`, passed: false })),
            { concurrency: parallel },
        );
        const blocks = new Map(reports.flatMap(({ diagnostics }) => diagnostics.split(DIAGNOSTIC_SPLIT).map((block) => [block.replace(/^(?:In file included from [^\n]*\n)+/v, ''), block] as const)));
        const diagnosticText = [...blocks.values()].join('');
        yield* diagnosticText.length > 0 ? Effect.sync(() => stderr.write(diagnosticText)) : Effect.void;
        yield* reports.every(Struct.get('passed')) ? Effect.void : NxError.of({ _tag: 'Refused', detail: 'Metal static analysis or AIR recursion check failed' }, project.name);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyzeExecutor };
