import { platform } from 'node:process';
import { createConformanceRule } from '@nx/conformance';
import { getOutputsForTargetAndConfiguration, joinPathFragments, parseJson } from '@nx/devkit';
import { Array, Match, Option, Predicate, Record, Result } from 'effect';
import { matchOutputPaths } from 'nx/src/native';

// --- [OPERATIONS] ----------------------------------------------------------------------

const exportTargets = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isObjectOrArray, (entries) => Object.values(entries).flatMap(exportTargets)),
        Match.when(Predicate.isString, (target) => (target.startsWith('./') && !target.includes('*') ? [target] : [])),
        Match.orElse(Array.empty<string>),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'typescript',
    category: 'reliability',
    description: 'Reports package exports pointing to files neither present nor produced by a project target.',
    implementation: ({ tree, projectGraph }) =>
        Promise.resolve({
            severity: 'high',
            details: {
                violations: Record.values(projectGraph.nodes).flatMap((node) => {
                    const {
                        name,
                        data: { root, metadata, targets = {} },
                    } = node;
                    const file = joinPathFragments(root, 'package.json');
                    const exports = Option.fromNullishOr(tree.isFile(file) ? tree.read(file, 'utf-8') : null).pipe(
                        Option.flatMap((text) => Result.getSuccess(Result.try((): unknown => parseJson(text)))),
                        Option.filter(Predicate.hasProperty('exports')),
                        Option.map((manifest) => exportTargets(manifest.exports)),
                        Option.getOrElse(Array.empty<string>),
                    );
                    const platforms: unknown = metadata?.['platforms'];
                    const missing = Array.isArray(platforms) && !platforms.includes(platform) ? [] : Array.dedupe(exports.map((target) => joinPathFragments(root, target))).filter((target) => !tree.isFile(target));
                    return Array.match(missing, {
                        onEmpty: Array.empty,
                        onNonEmpty: (files) => {
                            const outputs = Object.entries(targets).flatMap(([target, { configurations = {} }]) =>
                                [undefined, ...Object.keys(configurations)].map((configuration) => matchOutputPaths(getOutputsForTargetAndConfiguration({ project: name, target, ...(configuration !== undefined && { configuration }) }, {}, node), files)),
                            );
                            return files.flatMap((target, index) => (tree.exists(target) || !outputs.some((matches) => matches[index] === true) ? [{ sourceProject: name, file, message: `exports names missing file ${target}` }] : []));
                        },
                    });
                }),
            },
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
