import { posix, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { type CreateNodesContext, normalizePath, type TargetConfiguration } from '@nx/devkit';
import { getNamedInputs, quoteShellArg } from '@nx/devkit/internal';
import { isRooted, MACRO, PRESETS } from '@rasm/nx/cmake-presets';
import { above, type Anchor, EXECUTORS, inside, LISTED, PLATFORM, projected, resolveProviders, type Stated, tagged, templated, type Verbs } from '@rasm/nx/inference';
import { Array, Filter, Option, Predicate, Record, Schema, UndefinedOr } from 'effect';
import plugin from '#/package.json' with { type: 'json' };
import { isContained, REGISTRY, type Tree, WORKING, type Workflow } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHELL = new RegExp(`${MACRO.source}|[\\\\"\`$]`, 'gu');
const SCRIPTS = { compiler: fileURLToPath(import.meta.resolve('#/compiler.cmake')), environment: fileURLToPath(import.meta.resolve('#/environment.cmake')) };

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }).annotate({
        description: 'outputPath: workspace folder each member writes its CPack archives under as <outputPath>/cpack, {projectName} naming the member, absent writes archives under packages in the member build folder',
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const line = (argv: readonly string[]) => argv.map((word) => (word.search(MACRO) === -1 ? quoteShellArg(word) : `"${word.replaceAll(SHELL, (held: string, space: string | undefined, name: string | undefined) => (space === undefined ? `\\${held}` : `\${${name}}`))}"`)).join(' ');

const pathInputs = (paths: readonly string[]) => {
    const [files, outside] = Array.partition(paths, Filter.fromPredicate(isContained));
    return [...files.map(templated('.')), ...outside.map((file) => ({ runtime: line(['cmake', '-E', 'cat', file]) }))];
};

const preset = (name: string | undefined) => Array.fromNullishOr(name).flatMap((stated) => ['--preset', stated]);

const readFlag = (workflow: Workflow, flag: string) => workflow.tidy.map(({ launcher }) => Array.findFirst(launcher.split(';'), (word) => (word.startsWith(flag) ? Option.some(word.slice(flag.length)) : Option.none())));

const vary = <A>(workflows: readonly Workflow[], each: (workflow: Workflow) => A) => Option.map(Array.head(workflows), (first) => ({ options: each(first), configurations: Record.fromIterableWith(Array.drop(workflows, 1), (workflow) => [workflow.name, each(workflow)] as const) }));

const from = (base: string) => (at: string) => (isRooted(at) ? at : posix.normalize(posix.relative(base, at)));

const memberProject = (tree: Tree, member: Tree['members'][number], { outputPath }: Options, workflows: Array.NonEmptyReadonlyArray<Workflow>, declared: Stated, context: CreateNodesContext, anchor: Anchor) => {
    const head = Option.getOrElse(
        Array.findFirst(workflows, (workflow) => isContained(workflow.tree)),
        () => Array.headNonEmpty(workflows),
    );
    const compiling = member.compiled ? [head, ...workflows.filter((workflow) => workflow !== head)] : [];
    const cached = compiling.filter((workflow) => isContained(workflow.tree));
    const reads = new Set(workflows.flatMap(({ reads: held }) => held));
    const unread = new Set(tree.workflows.flatMap(({ reads: held }) => held)).difference(reads);
    const all = posix.join(member.build, 'all');
    const within = from(tree.root);
    const sources = ['default', '^default', ...Option.toArray(Option.map(resolveProviders(anchor, plugin.name), (projects) => ({ input: 'default', projects }))), { externalDependencies: [] }];
    const scripts = Record.map(SCRIPTS, (at) => normalizePath(relative(context.workspaceRoot, at)));
    const runCommands = ({ toolchain, reads: seeds }: Workflow, commands: readonly (readonly string[])[], forwarded?: readonly string[]) => ({
        cwd: tree.root,
        parallel: false,
        commands: commands.map((argv) => ({
            command: line(['cmake', ...Array.fromNullishOr(toolchain).map((at) => `-DTOOLCHAIN=${within(at)}`), `-DREADS=${[PRESETS, ...seeds.map(within)].join(';')}`, '-P', within(scripts.environment), '--', ...argv]),
            forwardAllArgs: argv === forwarded,
        })),
    });
    const target = (stated: TargetConfiguration): TargetConfiguration => ({ executor: 'nx:run-commands', parallelism: false, inputs: sources, ...stated });
    const plan = (workflow: Workflow, defines: Readonly<Record<string, string>> = {}) => {
        const reset: Readonly<Record<string, string>> = Record.fromIterableWith(workflow.tidy, ({ variable }) => [`${variable}_EXPORT_FIXES_DIR`, ''] as const);
        return {
            folder: posix.join(workflow.tree, member.build),
            configure: ['cmake', '--preset', workflow.configure, ...Record.collect({ ...reset, ...defines }, (name, value) => `-D${name}=${value}`)],
            build: ['cmake', '--build', within(workflow.tree), ...preset(workflow.build), '--target', all],
        };
    };
    const checked = Array.findFirst(cached, ({ tidy }) => tidy.length > 0);
    const packing = Array.findFirst(member.packaged ? tree.packages : [], ({ name: stated, configurePreset }) => Array.findFirst(cached, ({ configure }) => configure === configurePreset).pipe(Option.map((workflow) => ({ workflow, stated }))));
    const cpack = Option.map(packing, ({ workflow, stated }) => {
        const { folder, configure, build } = plan(workflow);
        const archives = UndefinedOr.match(outputPath, { onUndefined: () => posix.join(folder, 'packages'), onDefined: (at) => posix.join(at, 'cpack') });
        const run = from(workflow.tree);
        const packed = ['cpack', '--preset', stated, '--config', run(posix.join(folder, 'CPackConfig.cmake')), '-B', run(folder), '-D', `CPACK_OUTPUT_FILE_PREFIX=${run(archives)}`];
        return target({
            options: runCommands(workflow, [configure, build, ['cmake', '-E', 'rm', '-rf', within(archives)], packed], packed),
            cache: true,
            outputs: [templated(member.root)(archives)],
            metadata: { description: `Builds ${member.name} in workflow ${workflow.name}, empties its package folder, and packs its install tree with cpack, which names the archive`, help: { command: 'cpack --help', example: { args: ['--verbose'] } } },
        });
    });
    const installed = isContained(head.tree) ? [`--x-install-root=${posix.join(from(member.root)(head.tree), 'vcpkg_installed')}`] : [];
    const tools: Verbs = {
        build: Record.getSomes({
            cmake: Option.map(
                vary(cached, (workflow) => {
                    const { folder, configure, build } = plan(workflow);
                    return { ...runCommands(workflow, [configure, build]), outputs: [templated('.')(folder)] };
                }),
                (row) => target({ ...row, cache: true, outputs: ['{options.outputs.0}'], metadata: { description: `Builds the ${all} target of the tree its workflow preset configures with cmake --build, every target ${member.name} adds`, help: { command: 'cmake --build', example: {} } } }),
            ),
        }),
        pack: Record.getSomes({ cpack }),
        check: Record.getSomes({
            'clang-tidy': Option.map(checked, (workflow) => {
                const { configure, build } = plan(workflow);
                const looked = [...above(posix.dirname(member.root)), posix.join(member.root, '**')].map((at) => posix.join(at, '.clang-tidy'));
                const configs = Array.dedupe(readFlag(workflow, '--config-file=').flatMap(Option.match({ onNone: () => looked, onSome: (at) => [posix.normalize(at.replaceAll(WORKING, tree.root))] })));
                const programs = Array.dedupe(workflow.tidy.flatMap(({ launcher }) => launcher.split(';', 1)));
                return target({
                    options: runCommands(workflow, [configure, build], build),
                    cache: true,
                    inputs: [...sources, ...pathInputs(configs), ...programs.map((program) => ({ runtime: line([program, '--version']) }))],
                    metadata: {
                        description: `Builds the ${all} target of the tree workflow ${workflow.name} configures, whose units and header-set verification compile under clang-tidy, reporting their findings and failed verification as errors`,
                        help: { command: 'cmake --build', example: { args: ['--verbose'] } },
                    },
                });
            }),
        }),
        fix: Record.getSomes({
            'clang-tidy': Option.map(checked, (workflow) => {
                const fixer = 'clang-apply-replacements';
                const { folder, configure, build } = plan(
                    workflow,
                    Record.fromEntries(
                        workflow.tidy.flatMap(({ variable, launcher }) => [
                            [variable, `${launcher};--warnings-as-errors=-*`],
                            [`${variable}_EXPORT_FIXES_DIR`, fixer],
                        ]),
                    ),
                );
                const styled = Option.map(Option.firstSomeOf(readFlag(workflow, '--format-style=')), (style) => `--style=${style}`);
                const apply = [fixer, '--format', ...Option.toArray(styled), within(posix.join(folder, fixer))];
                return target({
                    options: runCommands(workflow, [configure, build, apply], apply),
                    metadata: {
                        description: `Builds the ${all} target of the tree workflow ${workflow.name} configures with clang-tidy findings as warnings, then applies the replacements clang-tidy exports for its units and formats the changed lines with clang-apply-replacements`,
                        help: { command: 'clang-apply-replacements --help', example: { args: ['--ignore-insert-conflict'] } },
                    },
                });
            }),
        }),
        test: Record.getSomes({
            ctest: Option.map(
                vary(member.tested && head.test !== undefined ? cached.filter(({ test }) => test !== undefined) : [], (workflow) => {
                    const { folder, configure } = plan(workflow);
                    const ctest = ['ctest', ...preset(workflow.test), '--test-dir', within(folder)];
                    return runCommands(workflow, [configure, ctest, ...Array.fromNullishOr(workflow.after).map((stated) => ['cmake', '--build', within(workflow.tree), '--preset', stated])], ctest);
                }),
                (row) => target({ ...row, cache: true, dependsOn: ['build--cmake'], metadata: { description: `Runs the tests of ${member.name} with ctest, the test preset deciding whether none is an error`, help: { command: 'ctest --help', example: { args: ['--verbose'] } } } }),
            ),
        }),
        install: Record.getSomes({
            cmake: Option.map(
                vary(compiling, (workflow) => {
                    const { folder, configure, build } = plan(workflow);
                    const install = ['cmake', '--install', within(folder)];
                    return runCommands(workflow, [configure, build, install], install);
                }),
                (row) => target({ ...row, metadata: { description: `Builds ${member.name}, then installs it under the install prefix its configure preset states with cmake --install`, help: { command: 'cmake --install', example: { args: ['--verbose'] } } } }),
            ),
        }),
        upgrade: Array.match(member.registries, {
            onEmpty: () => ({}),
            onNonEmpty: (held) => ({
                vcpkg: {
                    executor: EXECUTORS.upgrade,
                    options: {
                        cwd: member.root,
                        commands: held.map(({ folder }) => ['vcpkg', 'x-update-baseline', `--x-manifest-root=${from(member.root)(folder)}`, ...installed] as const).map((apply) => ({ apply, preview: [...apply, '--dry-run'] })),
                    },
                    inputs: [...held.flatMap(({ inputs }) => inputs).map(templated('.')), { externalDependencies: [] }],
                    metadata: { description: `Moves the baselines ${LISTED.format(held.map(({ folder }) => posix.join(folder, REGISTRY.manifest)))} state to the newest commit of each registry with vcpkg x-update-baseline`, help: { command: 'vcpkg help x-update-baseline', example: { options: { dryRun: true } } } },
                },
            }),
        }),
        attach: Record.getSomes({ gh: Option.as(cpack, { dependsOn: ['pack--cpack'] }) }),
    };
    const released = Option.isSome(cpack);
    return projected(member.root, 'cmake', tools, declared, anchor, {
        name: member.name,
        tags: [...(member.compiled ? ['technology:cmake'] : []), ...(released ? tagged(context.nxJsonConfiguration) : []), ...head.confined.map((platform) => `os:${platform}`)],
        ...(released && { release: { version: { versionActions: `${plugin.name}/release/version-actions` } } }),
        ...(member.compiled && {
            namedInputs: {
                default: [
                    ...(getNamedInputs(member.root, context)['default'] ?? ['{projectRoot}/**/*']),
                    ...pathInputs(
                        Array.dedupe([
                            ...tree.inputs.filter((file) => !unread.has(file) && !tree.members.some(({ root }) => root !== tree.root && root !== member.root && inside(root)(file))),
                            ...[...reads].filter(isContained),
                            ...cached.flatMap(({ reads: held }) => held.filter(Predicate.not(isContained))),
                            ...member.inputs,
                        ]),
                    ),
                    { runtime: 'cmake --version' },
                    ...Array.dedupe(cached.flatMap(({ toolchain }) => Array.fromNullishOr(toolchain))).map((file) => ({ runtime: line(['cmake', `-DTOOLCHAIN=${file}`, '-P', scripts.compiler]) })),
                    ...(tree.inputs.some((file) => posix.basename(file) === REGISTRY.manifest) ? [{ runtime: 'vcpkg version' }] : []),
                    PLATFORM,
                ],
            },
        }),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { memberProject, Options };
