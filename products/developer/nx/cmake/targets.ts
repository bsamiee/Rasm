import { posix } from 'node:path';
import type { CreateNodesContext, TargetConfiguration } from '@nx/devkit';
import { getNamedInputs, quoteShellArg } from '@nx/devkit/internal';
import { above, type Anchor, aggregated, EXECUTORS, inside, PLATFORM, type Stated, tagged, templated, type Verbs } from '@rasm/nx/inference';
import { Array, Option, Record, UndefinedOr } from 'effect';
import plugin from '#/package.json' with { type: 'json' };
import { configured, MACRO, PACKAGING, REGISTRY, type Tree, WORKING, type Workflow } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHELL = new RegExp(`${MACRO.source}|[\\\\"\`$]`, 'gu');

// --- [OPERATIONS] ----------------------------------------------------------------------

const shelled = (word: string) => (word.search(MACRO) === -1 ? quoteShellArg(word) : `"${word.replaceAll(SHELL, (held: string, space: string | undefined, name: string | undefined) => (space === undefined ? `\\${held}` : `\${${name}}`))}"`);

const line = (argv: readonly string[]) => argv.map(shelled).join(' ');

const preset = (name: string | undefined) => Array.fromNullishOr(name).flatMap((stated) => ['--preset', stated]);

const flagged = (workflow: Workflow, flag: string) => workflow.tidy.map(({ launcher }) => Array.findFirst(launcher.split(';'), (word) => (word.startsWith(flag) ? Option.some(word.slice(flag.length)) : Option.none())));

const varied = <A>(workflows: readonly Workflow[], each: (workflow: Workflow) => A) =>
    Option.map(Array.head(workflows), (first) => ({
        options: each(first),
        ...(workflows.length > 1 && { configurations: Record.fromIterableWith(Array.drop(workflows, 1), (workflow) => [workflow.name, each(workflow)] as const) }),
    }));

const memberProject = (tree: Tree, member: Tree['members'][number], { outputPath }: { readonly outputPath?: string }, workflows: Array.NonEmptyReadonlyArray<Workflow>, declared: Stated, context: CreateNodesContext, anchor: Anchor) => {
    const head = Option.getOrElse(
        Array.findFirst(workflows, ({ contained }) => contained),
        () => Array.headNonEmpty(workflows),
    );
    const compiling = workflows.filter(() => member.compiled);
    const cached = compiling.filter(({ contained }) => contained);
    const tested = head.test === undefined ? [] : cached.filter(({ test }) => test !== undefined);
    const within = (at: string) => posix.relative(tree.root, at) || '.';
    const checked = Array.findFirst(cached, ({ tidy }) => tidy.length > 0);
    const packing = Array.findFirst(tree.packages, ({ name: stated, configurePreset }) => Array.findFirst(cached, ({ configure }) => member.packaged && configure === configurePreset).pipe(Option.map((workflow) => ({ workflow, stated }))));
    const sources = ['default', '^default', { externalDependencies: [] }];
    const looked = [...above(posix.dirname(member.root)), posix.join(member.root, '**')].map((at) => posix.join(at, '.clang-tidy'));
    const tidied = (workflow: Workflow) => [
        ...Array.dedupe(
            flagged(workflow, '--config-file=')
                .flatMap(Option.match({ onNone: () => looked, onSome: (at) => [posix.normalize(at.replaceAll(WORKING, tree.root))] }))
                .map(templated('.')),
        ),
        ...Array.dedupe(workflow.tidy.flatMap(({ launcher }) => launcher.split(';', 1))).map((program) => ({ runtime: `${line([program])} --version` })),
    ];
    const planned = (workflow: Workflow, defines: Readonly<Record<string, string>> = {}) => {
        const configure = configured(workflow.configure, { ...Record.fromIterableWith(workflow.tidy, ({ variable }) => [`${variable}_EXPORT_FIXES_DIR`, ''] as const), ...defines });
        const ran = (commands: readonly (readonly string[])[], forwarded?: number) => ({
            cwd: tree.root,
            parallel: false,
            commands: [configure, ...commands].map((argv, at) => ({ command: line(argv), forwardAllArgs: at - 1 === forwarded })),
        });
        return { folder: posix.join(workflow.tree, member.build), ran };
    };
    type Run = ReturnType<ReturnType<typeof planned>['ran']>;
    const build = (workflow: Workflow) => ['cmake', '--build', within(workflow.tree), ...preset(workflow.build), '--target', posix.join(member.build, 'all')];
    const target = (help: string, description: string, row: { readonly options: Run; readonly configurations?: Readonly<Record<string, Run>> }, extra: Partial<TargetConfiguration>): TargetConfiguration => ({
        executor: 'nx:run-commands',
        ...row,
        parallelism: false,
        inputs: sources,
        metadata: { description, help: { command: `${help} --help`, example: row.options.commands.some(({ forwardAllArgs }) => forwardAllArgs) ? { args: ['--verbose'] } : {} } },
        ...extra,
    });
    const builds = (workflow: Workflow) => {
        const { folder, ran } = planned(workflow);
        return { ...ran([build(workflow)]), outputs: [templated('.')(folder)] };
    };
    const tests = (workflow: Workflow) => {
        const { folder, ran } = planned(workflow);
        const after = Array.fromNullishOr(workflow.after).map((stated) => ['cmake', '--build', within(workflow.tree), '--preset', stated]);
        return ran([['ctest', ...preset(workflow.test), '--test-dir', within(folder)], ...after], 0);
    };
    const installs = (workflow: Workflow) => {
        const { folder, ran } = planned(workflow);
        return ran([build(workflow), ['cmake', '--install', within(folder)]], 1);
    };
    const fixes = (workflow: Workflow) => {
        const fixer = 'clang-apply-replacements';
        const defines = workflow.tidy.flatMap(({ variable, launcher: stated }) => [[variable, `${stated};--warnings-as-errors=-*`] as const, [`${variable}_EXPORT_FIXES_DIR`, fixer] as const]);
        const style = Option.getOrElse(Option.firstSomeOf(flagged(workflow, '--format-style=')), () => 'file');
        const { folder, ran } = planned(workflow, Object.fromEntries(defines));
        return ran([build(workflow), [fixer, '--format', `--style=${style}`, within(posix.join(folder, fixer))]], 1);
    };
    const compiled = Option.map(varied(cached, builds), (row) => target('cmake --build', `Builds the ${posix.join(member.build, 'all')} target of the tree its workflow preset configures with cmake --build, every target ${member.name} adds`, row, { cache: true, outputs: ['{options.outputs.0}'] }));
    const cpack = Option.map(packing, ({ workflow, stated }) => {
        const { folder, ran } = planned(workflow);
        const archives = UndefinedOr.match(outputPath, { onUndefined: () => posix.join(folder, 'packages'), onDefined: (at) => posix.join(at, 'cpack') });
        const run = (file: string) => posix.relative(workflow.tree, file) || '.';
        const packed = ['cpack', '--preset', stated, '--config', run(posix.join(folder, PACKAGING)), '-B', run(folder), '-D', `CPACK_OUTPUT_FILE_PREFIX=${run(archives)}`];
        return target(
            'cpack',
            `Builds ${member.name} in workflow ${workflow.name}, empties its package folder, and packs its install tree with cpack, which names the archive`,
            { options: ran([build(workflow), ['cmake', '-E', 'rm', '-rf', within(archives)], packed], 2) },
            {
                cache: true,
                outputs: [templated(member.root)(archives)],
            },
        );
    });
    const installed = head.contained ? [`--x-install-root=${posix.join(posix.relative(member.root, head.tree), 'vcpkg_installed')}`] : [];
    const tools: Verbs = {
        build: Record.getSomes({ cmake: compiled }),
        pack: Record.getSomes({ cpack }),
        check: Record.getSomes({
            'clang-tidy': Option.map(checked, (workflow) =>
                target('clang-tidy', `Reports the findings and failed header-set verification of ${member.name} in workflow ${workflow.name} as errors with clang-tidy`, { options: planned(workflow).ran([build(workflow)], 0) }, { cache: true, inputs: [...sources, ...tidied(workflow)] }),
            ),
        }),
        fix: Record.getSomes({ 'clang-tidy': Option.map(checked, (workflow) => target('clang-apply-replacements', `Applies the replacements clang-tidy exports for ${member.name} in workflow ${workflow.name}, then formats the changed lines with clang-apply-replacements`, { options: fixes(workflow) }, {})) }),
        test: Record.getSomes({ ctest: Option.map(varied(tested, tests), (row) => target('ctest', `Runs the tests of ${member.name} with ctest, the test preset deciding whether none is an error`, row, { cache: true, dependsOn: ['build--cmake'] })) }),
        install: Record.getSomes({ cmake: Option.map(varied(compiling, installs), (row) => target('cmake --install', `Builds ${member.name}, then installs it under the install prefix its configure preset states with cmake --install`, row, {})) }),
        upgrade: Array.match(member.registries, {
            onEmpty: () => ({}),
            onNonEmpty: (held) => ({
                vcpkg: {
                    executor: EXECUTORS.upgrade,
                    options: {
                        cwd: member.root,
                        commands: held.map(({ folder }) => ['vcpkg', 'x-update-baseline', `--x-manifest-root=${posix.relative(member.root, folder) || '.'}`, ...installed] as const).map((apply) => ({ apply, preview: [...apply, '--dry-run'] })),
                    },
                    inputs: [...held.flatMap(({ inputs }) => inputs).map(templated('.')), { externalDependencies: [] }],
                    metadata: { description: `Moves the baselines ${held.map(({ folder }) => posix.join(folder, 'vcpkg.json')).join(', ')} state to the newest commit of each registry with vcpkg x-update-baseline`, help: { command: 'vcpkg help x-update-baseline', example: { options: { dryRun: true } } } },
                },
            }),
        }),
    };
    const released = Option.isSome(cpack);
    const tags = [...(released ? tagged(context.nxJsonConfiguration) : []), ...head.confined.map((platform) => `os:${platform}`)];
    return {
        ...(Array.isReadonlyArrayNonEmpty(tags) && { tags }),
        ...(released && { release: { version: { versionActions: `${plugin.name}/release/version-actions` } } }),
        ...(member.compiled && {
            namedInputs: {
                default: [
                    ...(getNamedInputs(member.root, context)['default'] ?? ['{projectRoot}/**/*']),
                    ...tree.inputs.filter((file) => !tree.members.some(({ root }) => root !== tree.root && root !== member.root && inside(root)(file))).map(templated('.')),
                    ...Array.dedupe(cached.flatMap(({ inputs }) => inputs.files)).map(templated('.')),
                    ...Array.dedupe(cached.flatMap(({ inputs }) => inputs.outside)).map((file) => ({ runtime: line(['cmake', '-E', 'cat', file]) })),
                    { runtime: 'cmake --version' },
                    ...Array.dedupe(cached.flatMap(({ toolchain }) => Array.fromNullishOr(toolchain))).map((file) => ({ runtime: line(['cmake', `-DTOOLCHAIN=${file}`, '-P', tree.identifier]) })),
                    ...(tree.inputs.some((file) => posix.basename(file) === REGISTRY.manifest) ? [{ runtime: 'vcpkg version' }] : []),
                    PLATFORM,
                ],
            },
        }),
        targets: aggregated({ ...tools, clean: { ...(Option.isSome(compiled) && { cmake: { parallelism: false } }) }, attach: { ...(Option.isSome(cpack) && { gh: { dependsOn: ['pack--cpack'] } }) } }, declared, 'cmake', anchor),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { memberProject };
