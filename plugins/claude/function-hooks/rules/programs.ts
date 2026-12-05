import { Policy } from '@rasm/agent-policy/policy';
import type { Invocation } from '@rasm/shell/invocation';
import { Array, Effect, Option, Record, Schema } from 'effect';
import { execute } from '#/rules/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SED_SUBSTITUTION = /^s(?<mark>[^\w\s\\]).*\k<mark>.*\k<mark>[gpiI\d]*$/su;
const stringLiteral = /"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'/gu;
const languages = {
    awk: { aliases: ['gawk', 'mawk'], effects: /\bprintf?\b[^;}\n]*\||\|\s*getline\b|\bsystem\s*\(/u },
    python: { aliases: ['python3'], effects: /\bshutil\.rmtree\(|\bos\.(?:system|popen|remove|removedirs)\(|\.(?:unlink|rmdir)\(/u },
    node: { aliases: [], effects: /\bchild_process\b|\b(?:unlink|rm|rmdir)(?:Sync)?\(/u },
} as const;
const homebrewInstall = {
    reason: 'installs outside Parametric_Forge, whose next switch uninstalls unlisted packages',
    values: {
        'one-off': 'nix run nixpkgs#<name> -- <args>',
        'machine tool': 'Parametric_Forge Nix package or modules/darwin/homebrew/casks.nix cask',
        'workspace tool': 'Rasm .config/mise.toml [tools] row',
        'xcode build log': 'xcrun xcresulttool get log --type build --path <xcresult>',
    },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const InfoPlist = Schema.fromJsonString(Schema.Struct({ CFBundlePackageType: Schema.optionalKey(Schema.String), OSAScriptingDefinition: Schema.optionalKey(Schema.String), OSAScriptingDefinitionIsDynamic: Schema.optionalKey(Schema.Boolean) }));

// --- [RULES] ---------------------------------------------------------------------------

const programs = new Policy({
    ...Record.fromEntries(
        Record.collect(languages, (program, { aliases, effects }) => [
            `code.${program}`,
            {
                program,
                aliases,
                decide: (invocation: Invocation) => {
                    const inline = invocation.arguments.collect('code').flatMap(({ words }) => Array.take(words, 1).map(({ text }) => text));
                    const fed = invocation.stdin._tag === 'Text' && Option.exists(invocation.arguments.input, ({ roles }) => roles.includes('code')) ? [invocation.stdin.text] : [];
                    const written = Option.getOrElse(Option.map(Option.all([...inline, ...fed]), Array.join('\n')), () => '');
                    return effects.test(written.replaceAll(stringLiteral, '""')) ? [Policy.Verdict.Deny({ subject: `${program} inline code`, reason: 'runs commands or deletes files, unjudged', values: { instead: 'run each as its own shell command' } })] : [];
                },
            },
        ]),
    ),
    'git.worktree.second': { program: 'git', path: ['worktree', 'add'], when: ['-f', '--force'], deny: 'overrides the refusal of a branch or path another worktree holds', values: { instead: 'drop it, or work in the worktree `git worktree list` shows' } },
    'git.reflog.delete': { program: 'git', path: ['reflog', ['delete', 'drop', 'expire']], deny: 'erases the record that recovers lost commits', values: { instead: 'run git gc, which expires entries past gc.reflogExpire' } },
    'sed.suffix': {
        program: 'sed',
        decide: (sed) =>
            sed.flags
                .filter((bound) => bound.spells('-i') && bound.values.some((value) => value.test(/^-/u) || value.test(SED_SUBSTITUTION)))
                .flatMap(({ spelled, values }) => {
                    const value = Option.flatMap(Array.head(values), ({ node }) => node);
                    const expression = Option.flatMap(Array.head(values), ({ text }) => text);
                    return Option.toArray(Option.all([spelled.node, expression])).map(([word, given]) =>
                        Policy.Verdict.Edit({
                            apply: (editor) => [Option.match(value, { onNone: () => editor.replace(word, ['-i', '', given]), onSome: () => editor.after(word, ['']) })],
                        }),
                    );
                }),
    },
    'pnpm.patch': { program: 'pnpm', path: [['patch', 'patch-commit']], deny: "changes a dependency's source", values: { instead: 'set its option or the tsconfig reading it, or take a newer release' } },
    'brew.install': {
        program: 'brew',
        path: [['install', 'instal', 'reinstall', 'tap', 'exec', 'x']],
        decide: (brew) => (Array.isReadonlyArrayNonEmpty(brew.operands) && !brew.has('-n', '--dry-run') ? [Policy.Verdict.Deny({ subject: brew.label, ...homebrewInstall })] : []),
    },
    'brew.bundle': {
        program: 'brew',
        path: ['bundle'],
        decide: (brew) => (Option.match(Array.get(brew.subcommands, 1), { onNone: () => true, onSome: (verb) => verb.spells('install') }) || brew.has('--install') ? [Policy.Verdict.Deny({ subject: brew.label, ...homebrewInstall })] : []),
    },
    'sdef.launch': {
        program: 'sdef',
        decide: Effect.fnUntraced(function* (sdef, { cwd, path }) {
            const bundles = Array.getSomes(sdef.operands.map(({ word }) => word.text)).map((given) => path.resolve(cwd, given));
            const plists = yield* Effect.forEach(bundles, (bundle) => execute(cwd)(['plutil', '-convert', 'json', '-o', '-', '--', path.join(bundle, 'Contents', 'Info.plist')]));
            return Array.zip(bundles, plists)
                .filter(([, stdout]) =>
                    Option.exists(Option.flatMap(stdout, Schema.decodeOption(InfoPlist)), ({ CFBundlePackageType = 'APPL', OSAScriptingDefinition, OSAScriptingDefinitionIsDynamic }) => CFBundlePackageType === 'APPL' && (OSAScriptingDefinition === undefined || OSAScriptingDefinitionIsDynamic === true)),
                )
                .map(([bundle]) =>
                    Policy.Verdict.Deny({
                        subject: `sdef ${bundle}`,
                        reason: 'launches the application, its Info.plist names no static OSAScriptingDefinition',
                        values: { instead: 'read the .scriptSuite and .scriptTerminology pair or the aete .rsrc file under Contents/Resources' },
                    }),
                );
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { programs };
