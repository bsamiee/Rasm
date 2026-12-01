import { isAbsolute, posix, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { type CreateNodesContext, normalizePath, type TargetConfiguration } from '@nx/devkit';
import { getNamedInputs, quoteShellArg } from '@nx/devkit/internal';
import { above, type Anchor, EXECUTORS, inside, PLATFORM, projected, type Stated, tagged, templated, type Verbs } from '@rasm/nx/inference';
import { Array, Option, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import plugin from '#/package.json' with { type: 'json' };
import { contained, MACRO, REGISTRY, type Tree, WORKING, type Workflow } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHELL = new RegExp(`${MACRO.source}|[\\\\"\`$]`, 'gu');
const PROBE = fileURLToPath(import.meta.resolve('#/compiler.cmake'));
const LISTED = new Intl.ListFormat('en', { type: 'conjunction' });

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }).annotate({
        description: 'outputPath: workspace folder each member writes its CPack archives under as <outputPath>/cpack, {projectName} naming the member, absent writes archives under packages in the member build folder',
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const shelled = (word: string) => (word.search(MACRO) === -1 ? quoteShellArg(word) : `"${word.replaceAll(SHELL, (held: string, space: string | undefined, name: string | undefined) => (space === undefined ? `\\${held}` : `\${${name}}`))}"`);

const line = (argv: readonly string[]) => argv.map(shelled).join(' ');

const contents = (file: string) => ({ runtime: line(['cmake', '-E', 'cat', file]) });

const preset = (name: string | undefined) => Array.fromNullishOr(name).flatMap((stated) => ['--preset', stated]);

const flagged = (workflow: Workflow, flag: string) => workflow.tidy.map(({ launcher }) => Array.findFirst(launcher.split(';'), (word) => (word.startsWith(flag) ? Option.some(word.slice(flag.length)) : Option.none())));

const varied = <A>(workflows: readonly Workflow[], each: (workflow: Workflow) => A) =>
    Option.map(Array.head(workflows), (first) => ({
        options: each(first),
        ...(workflows.length > 1 && { configurations: Record.fromIterableWith(Array.drop(workflows, 1), (workflow) => [workflow.name, each(workflow)] as const) }),
    }));

const from = (base: string) => (at: string) => (isAbsolute(at) ? at : posix.normalize(posix.relative(base, at)));

const memberProject = (tree: Tree, member: Tree['members'][number], { outputPath }: Options, workflows: Array.NonEmptyReadonlyArray<Workflow>, declared: Stated, context: CreateNodesContext, anchor: Anchor) => {
    const head = Option.getOrElse(Array.findFirst(workflows, Struct.get('contained')), () => Array.headNonEmpty(workflows));
    const compiling: readonly Workflow[] = member.compiled ? workflows : [];
    const cached = compiling.filter(Struct.get('contained'));
    const tested = head.test === undefined ? [] : cached.filter(({ test }) => test !== undefined);
    const within = from(tree.root);
    const removal = (at: string) => ['cmake', '-E', 'rm', '-rf', within(at)];
    const ran = (commands: readonly (readonly string[])[], forwarded?: readonly string[]) => ({
        cwd: tree.root,
        parallel: false,
        commands: commands.map((argv) => ({ command: line(argv), forwardAllArgs: argv === forwarded })),
    });
    const checked = Array.findFirst(cached, ({ tidy }) => tidy.length > 0);
    const packing = Array.findFirst(member.packaged ? tree.packages : [], ({ name: stated, configurePreset }) => Array.findFirst(cached, ({ configure }) => configure === configurePreset).pipe(Option.map((workflow) => ({ workflow, stated }))));
    const sources = ['default', '^default', { externalDependencies: [] }];
    const looked = [...above(posix.dirname(member.root)), posix.join(member.root, '**')].map((at) => posix.join(at, '.clang-tidy'));
    const tidied = (workflow: Workflow) => {
        const [files, outside] = Array.partition(Array.dedupe(flagged(workflow, '--config-file=').flatMap(Option.match({ onNone: () => looked, onSome: (at) => [posix.normalize(at.replaceAll(WORKING, tree.root))] }))), (at) => (contained(at) ? Result.succeed(at) : Result.fail(at)));
        return [...files.map(templated('.')), ...outside.map(contents), ...Array.dedupe(workflow.tidy.flatMap(({ launcher }) => launcher.split(';', 1))).map((program) => ({ runtime: `${line([program])} --version` }))];
    };
    const planned = (workflow: Workflow, defines: Readonly<Record<string, string>> = {}) => {
        const reset: Readonly<Record<string, string>> = Record.fromIterableWith(workflow.tidy, ({ variable }) => [`${variable}_EXPORT_FIXES_DIR`, ''] as const);
        const build = ['cmake', '--build', within(workflow.tree), ...preset(workflow.build), '--target', posix.join(member.build, 'all')];
        return {
            folder: posix.join(workflow.tree, member.build),
            configure: ['cmake', '--preset', workflow.configure, '-S', '.', ...Record.collect({ ...reset, ...defines }, (name, value) => `-D${name}=${value}`)],
            build,
            lint: [...build, ...member.verifiers.filter(({ set }) => workflow.verifies[set]).map(({ target }) => target)],
        };
    };
    type Run = ReturnType<typeof ran>;
    const target = (help: string, description: string, row: { readonly options: Run; readonly configurations?: Readonly<Record<string, Run>> }, extra: Partial<TargetConfiguration>): TargetConfiguration => ({
        executor: 'nx:run-commands',
        ...row,
        parallelism: false,
        inputs: sources,
        metadata: { description, help: { command: `${help} --help`, example: row.options.commands.some(({ forwardAllArgs }) => forwardAllArgs) ? { args: ['--verbose'] } : {} } },
        ...extra,
    });
    const builds = (workflow: Workflow) => {
        const { folder, configure, build } = planned(workflow);
        return { ...ran([configure, build]), outputs: [templated('.')(folder)] };
    };
    const tests = (workflow: Workflow) => {
        const { folder, configure } = planned(workflow);
        const ctest = ['ctest', ...preset(workflow.test), '--test-dir', within(folder)];
        const after = Array.fromNullishOr(workflow.after).map((stated) => ['cmake', '--build', within(workflow.tree), '--preset', stated]);
        return ran([configure, ctest, ...after], ctest);
    };
    const installs = (workflow: Workflow) => {
        const { folder, configure, build } = planned(workflow);
        const install = ['cmake', '--install', within(folder)];
        return ran([configure, build, install], install);
    };
    const checks = (workflow: Workflow) => {
        const { folder, configure, lint } = planned(workflow);
        return ran([removal(folder), configure, lint], lint);
    };
    const fixes = (workflow: Workflow) => {
        const fixer = 'clang-apply-replacements';
        const defines = workflow.tidy.flatMap(({ variable, launcher: stated }) => [[variable, `${stated};--warnings-as-errors=-*`] as const, [`${variable}_EXPORT_FIXES_DIR`, fixer] as const]);
        const style = Option.getOrElse(Option.firstSomeOf(flagged(workflow, '--format-style=')), () => 'file');
        const { folder, configure, lint } = planned(workflow, Object.fromEntries(defines));
        const apply = [fixer, '--format', `--style=${style}`, within(posix.join(folder, fixer))];
        return ran([removal(folder), configure, lint, apply], apply);
    };
    const compiled = Option.map(varied(cached, builds), (row) => target('cmake --build', `Builds the ${posix.join(member.build, 'all')} target of the tree its workflow preset configures with cmake --build, every target ${member.name} adds`, row, { cache: true, outputs: ['{options.outputs.0}'] }));
    const cpack = Option.map(packing, ({ workflow, stated }) => {
        const { folder, configure, build } = planned(workflow);
        const archives = UndefinedOr.match(outputPath, { onUndefined: () => posix.join(folder, 'packages'), onDefined: (at) => posix.join(at, 'cpack') });
        const run = from(workflow.tree);
        const packed = ['cpack', '--preset', stated, '--config', run(posix.join(folder, 'CPackConfig.cmake')), '-B', run(folder), '-D', `CPACK_OUTPUT_FILE_PREFIX=${run(archives)}`];
        return target(
            'cpack',
            `Builds ${member.name} in workflow ${workflow.name}, empties its package folder, and packs its install tree with cpack, which names the archive`,
            { options: ran([configure, build, removal(archives), packed], packed) },
            {
                cache: true,
                outputs: [templated(member.root)(archives)],
            },
        );
    });
    const installed = head.contained ? [`--x-install-root=${posix.join(from(member.root)(head.tree), 'vcpkg_installed')}`] : [];
    const tools: Verbs = {
        build: Record.getSomes({ cmake: compiled }),
        pack: Record.getSomes({ cpack }),
        check: Record.getSomes({
            'clang-tidy': Option.map(checked, (workflow) =>
                target(
                    'clang-tidy',
                    `Removes the build folder of ${member.name} in workflow ${workflow.name} and builds it again with each header-set verification target its configure preset enables, reporting the findings and failed verification of every unit as errors with clang-tidy`,
                    { options: checks(workflow) },
                    { cache: true, inputs: [...sources, ...tidied(workflow)] },
                ),
            ),
        }),
        fix: Record.getSomes({
            'clang-tidy': Option.map(checked, (workflow) =>
                target(
                    'clang-apply-replacements',
                    `Removes the build folder of ${member.name} in workflow ${workflow.name}, builds it again with each header-set verification target its configure preset enables, and applies the replacements clang-tidy exports for every unit, then formats the changed lines with clang-apply-replacements`,
                    { options: fixes(workflow) },
                    {},
                ),
            ),
        }),
        test: Record.getSomes({ ctest: Option.map(varied(tested, tests), (row) => target('ctest', `Runs the tests of ${member.name} with ctest, the test preset deciding whether none is an error`, row, { cache: true, dependsOn: ['build--cmake'] })) }),
        install: Record.getSomes({ cmake: Option.map(varied(compiling, installs), (row) => target('cmake --install', `Builds ${member.name}, then installs it under the install prefix its configure preset states with cmake --install`, row, {})) }),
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
    };
    const released = Option.isSome(cpack);
    const tags = [...(released ? tagged(context.nxJsonConfiguration) : []), ...head.confined.map((platform) => `os:${platform}`)];
    return projected(member.root, 'cmake', { ...tools, clean: { ...(Option.isSome(compiled) && { cmake: { parallelism: false } }) }, attach: { ...(Option.isSome(cpack) && { gh: { dependsOn: ['pack--cpack'] } }) } }, declared, anchor, {
        name: member.name,
        ...(Array.isReadonlyArrayNonEmpty(tags) && { tags }),
        ...(released && { release: { version: { versionActions: `${plugin.name}/release/version-actions` } } }),
        ...(member.compiled && {
            namedInputs: {
                default: [
                    ...(getNamedInputs(member.root, context)['default'] ?? ['{projectRoot}/**/*']),
                    ...tree.inputs.filter((file) => !tree.members.some(({ root }) => root !== tree.root && root !== member.root && inside(root)(file))).map(templated('.')),
                    ...member.inputs.files.map(templated('.')),
                    ...member.inputs.outside.map(contents),
                    { runtime: 'cmake --version' },
                    ...Array.dedupe(cached.flatMap(({ toolchain }) => Array.fromNullishOr(toolchain))).map((file) => ({ runtime: line(['cmake', `-DTOOLCHAIN=${file}`, '-P', normalizePath(relative(context.workspaceRoot, PROBE))]) })),
                    ...(tree.inputs.some((file) => posix.basename(file) === REGISTRY.manifest) ? [{ runtime: 'vcpkg version' }] : []),
                    PLATFORM,
                ],
            },
        }),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { LISTED, memberProject, Options };
