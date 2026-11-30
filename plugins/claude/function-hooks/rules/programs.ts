import type { Call, Table, Verdict } from '@rasm/agent-policy/policy';
import type { Invocation } from '@rasm/shell/invocation';
import { Array, Effect, FileSystem, Match, Option, Record, Schema, String } from 'effect';
import { RedirOperator } from 'sh-syntax';
import { covers, execute, rewrite } from '#/rules/rule';

// --- [TYPES] ---------------------------------------------------------------------------

interface Language {
    readonly aliases?: readonly string[];
    readonly sleep?: RegExp;
    readonly effects?: RegExp;
    readonly inPlace?: boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SED_SUBSTITUTION = /^s(?<mark>[^\w\s\\]).*\k<mark>.*\k<mark>[gpiI\d]*$/su;
const SYSTEM_TEMPORARY = /^(?:\/private)?\/tmp(?=\/(?!claude-))/u;
const SHELL_SYNTAX = /[$|&;<>()`]|^\w+=/u;
const SHELL_WRAPPER = /^(?:\S*\/)?(?:ba|z|da|k)?sh -c$/u;
const stringLiteral = /"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'/gu;
const statuses = ['nx', 'uv', 'dotnet', 'xcodebuild', 'swift', 'npm', 'pnpm', 'cargo', 'curl', 'pytest', 'vitest'];
const altering: ReadonlySet<string> = new Set(['tied', 'readonly', 'association']);
const rgFlags: Readonly<Record<string, string>> = { i: '--ignore-case', c: '--case-sensitive', w: '--word-regexp', s: '--multiline-dotall' };
const languages = {
    awk: { aliases: ['gawk', 'mawk'], effects: /\bprintf?\b[^;}\n]*\||\|\s*getline\b|\bsystem\s*\(/u },
    python: { aliases: ['python3'], sleep: /^\s*(?:import time\s*[;\n]\s*time|__import__\(['"]time['"]\))\.sleep\(\s*(?<seconds>\d+(?:\.\d+)?)\s*\)\s*;?\s*$/u, effects: /\bshutil\.rmtree\(|\bos\.(?:system|popen|remove|removedirs)\(|\.(?:unlink|rmdir)\(/u },
    node: { effects: /\bchild_process\b|\b(?:unlink|rm|rmdir)(?:Sync)?\(/u },
    perl: { sleep: /^\s*(?:select\(\s*undef\s*,\s*undef\s*,\s*undef\s*,\s*|sleep\(?\s*)(?<seconds>\d+(?:\.\d+)?)\s*\)?\s*;?\s*$/u, inPlace: true },
    ruby: { inPlace: true },
    osascript: { sleep: /^\s*delay\s+(?<seconds>\d+(?:\.\d+)?)\s*$/u },
} satisfies Record<string, Language>;

// --- [MODELS] --------------------------------------------------------------------------

const InfoPlist = Schema.fromJsonString(Schema.Struct({ CFBundlePackageType: Schema.optionalKey(Schema.String), OSAScriptingDefinition: Schema.optionalKey(Schema.String), OSAScriptingDefinitionIsDynamic: Schema.optionalKey(Schema.Boolean) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const codeOf = (invocation: Invocation) => invocation.arguments.collect('code').flatMap(({ words }) => Array.take(words, 1));
const takesScript = ({ flag, values }: Invocation['flags'][number]) => flag.spells('-i') && values.some((value) => value.test(/^-/u) || value.test(SED_SUBSTITUTION));
const readsInput = (invocation: Invocation) => {
    const { input, positional, opaque } = invocation.arguments;
    const valued = invocation.flags.some(({ flag }) =>
        Option.exists(
            Option.flatMap(invocation.usage, (usage) => usage.value(flag)),
            ({ roles }) => roles.includes('read'),
        ),
    );
    const exempt = (invocation.runs('sed') && invocation.flags.some(takesScript)) || (invocation.runs('read') && invocation.has('-t')) || (invocation.runs('awk') && codeOf(invocation).every((word) => word.test(/^\s*BEGIN\s*\{[\s\S]*\}\s*$/u)));
    return !opaque && Option.exists(input, ({ roles }) => roles.includes('read') || roles.includes('shell')) && !positional.some(({ slot }) => slot.tree) && !valued && !exempt;
};
const closes = (invocation: Invocation) => invocation.runs('head') || (invocation.runs('grep', 'rg') && invocation.has('-q', '--quiet', '-m', '--max-count', '-l', '--files-with-matches'));
const writesBefore = (invocations: readonly Invocation[], reader: Invocation, path: string) => invocations.some((other) => other.start < reader.start && (other.arguments.opaque || other.writes.some(({ text }) => Option.contains(text, path))));
const isInstalled = Effect.fnUntraced(function* (invocation: Invocation, { script, path }: Call) {
    const fs = yield* FileSystem.FileSystem;
    const folders = (script.dialect.environment['PATH'] ?? '').split(':');
    const candidates = Option.toArray(invocation.name).flatMap((name) => folders.map((folder) => path.join(folder, name)));
    return Option.isSome(yield* Effect.findFirst(candidates, (file) => Effect.orElseSucceed(fs.exists(file), () => false)));
});
const judgeCode = (name: keyof typeof languages) => {
    const { sleep, effects, inPlace }: Language = languages[name];
    return Effect.fnUntraced(function* (invocation: Invocation, { invocations, path }: Call) {
        const fs = yield* FileSystem.FileSystem;
        const executed = Option.flatMap(
            Array.findFirst(invocation.operands, ({ roles }) => roles.includes('execute')),
            ({ word }) => word.text,
        );
        const fed = invocation.stdin._tag === 'Text' && Option.exists(invocation.arguments.input, ({ roles }) => roles.includes('code')) ? [invocation.stdin.text] : [];
        const inline = Option.map(Option.all([...codeOf(invocation).map(({ text }) => text), ...fed]), (pieces) => pieces.join('\n').trim());
        const file = Option.flatMap(Option.all([executed, invocation.cwd]), ([given, cwd]) => Option.liftPredicate(path.resolve(cwd, given), (resolved) => path.dirname(resolved) === cwd && Option.contains(inline, '') && !writesBefore(invocations, invocation, resolved)));
        const source = yield* file.pipe(
            Effect.fromOption,
            Effect.flatMap((resolved) => fs.readFileString(resolved)),
            Effect.option,
        );
        const written = Option.getOrElse(inline, () => '');
        const seconds = Option.flatMap(Option.fromUndefinedOr(sleep), (pattern) => Option.fromNullishOr(pattern.exec(Option.match(source, { onNone: () => written, onSome: String.trim }))?.groups?.['seconds']));
        return Match.value({ seconds: Option.getOrUndefined(seconds), inPlace: inPlace === true && invocation.has('-i'), effects: effects?.test(written.replaceAll(stringLiteral, '""')) === true }).pipe(
            Match.when({ seconds: Match.string }, ({ seconds: given }) => rewrite(invocation, ['sleep', given])),
            Match.when({ inPlace: true }, () => [{ subject: `${name} -i`, deny: 'edits files in place, unjudged', values: { instead: 'sd where one pattern covers every change, else the Edit tool' } }]),
            Match.when({ effects: true }, () => [{ subject: `${name} inline code`, deny: 'runs commands or deletes files, unjudged', values: { instead: 'run each as its own shell command' } }]),
            Match.orElse(() => []),
        );
    });
};

// --- [RULES] ---------------------------------------------------------------------------

const programs: Table = {
    'stdin.empty': {
        action: 'Shell',
        decide: (script, { invocations }) => {
            const alone = invocations.filter(({ source }) => source === script.source).length === 1;
            return invocations
                .filter((invocation) => readsInput(invocation) && invocation.stdin._tag === 'Inherited')
                .flatMap((invocation) =>
                    Match.value({ span: Option.getOrUndefined(invocation.span), stmt: Option.getOrUndefined(invocation.node), local: invocation.source === script.source, nested: Option.isSome(invocation.stage) || invocation.within.length > 0, alone }).pipe(
                        Match.when({ span: Match.defined, local: true, nested: true }, ({ span }): readonly Verdict<'Shell'>[] => [{ edit: (editor) => [editor.replace(span, [':'])] }, { subject: invocation.label, note: 'read empty standard input, became :', once: 'call' }]),
                        Match.when({ stmt: Match.defined, local: true, nested: false, alone: false }, ({ stmt }): readonly Verdict<'Shell'>[] => [{ edit: (editor) => [editor.remove(stmt)] }, { subject: invocation.label, note: 'read empty standard input, left the call', once: 'call' }]),
                        Match.orElse((): readonly Verdict<'Shell'>[] => [{ subject: invocation.label, deny: 'reads empty standard input', values: { instead: 'name its input file, or pipe or redirect its input' } }]),
                    ),
                );
        },
    },
    ...Record.fromEntries(Record.collect(languages, (program, { aliases = [] }: Language) => [`code.${program}`, { program, aliases, decide: judgeCode(program) }] as const)),
    'git.worktree.second': { program: 'git', path: ['worktree', 'add'], when: ['-f', '--force'], deny: 'gives a branch a second worktree', values: { instead: 'work in the worktree `git worktree list` shows for that branch' } },
    'git.worktree.remove': { program: 'git', path: ['worktree', 'remove'], when: ['-f', '--force'], deny: 'deletes a worktree with its uncommitted edits', values: { instead: 'commit or move its edits, then run `git worktree remove` without --force' } },
    'git.reflog.delete': { program: 'git', path: ['reflog', ['delete', 'drop', 'expire']], deny: 'erases the record that recovers lost commits', values: { instead: 'leave the reflog intact' } },
    'sed.suffix': {
        program: 'sed',
        decide: (sed) =>
            sed.flags.filter(takesScript).flatMap(({ spelled, values }) => {
                const value = Option.flatMap(Array.head(values), ({ node }) => node);
                const expression = Option.flatMap(Array.head(values), ({ text }) => text);
                return Option.toArray(Option.all([spelled.node, expression])).map(([word, given]) => ({
                    edit: (editor) => [Option.match(value, { onNone: () => editor.replace(word, ['-i', '', given]), onSome: () => editor.after(word, ['']) })],
                }));
            }),
    },
    'ls.options': {
        program: 'ls',
        decide: (ls) =>
            Option.toArray(Option.flatMap(Array.head(ls.operands), ({ word }) => word.node)).flatMap((first) => {
                const flags = ls.flags.flatMap(({ spelled }) => Option.toArray(Option.all([spelled.node, spelled.text])));
                const late = Array.dedupeWith(
                    flags.filter(([word]) => word.start > first.start),
                    ([left], [right]) => left === right,
                );
                return Array.match(late, {
                    onEmpty: () => [],
                    onNonEmpty: (options) => [
                        {
                            edit: (editor) => [
                                editor.before(
                                    first,
                                    Array.map(options, ([, text]) => text),
                                ),
                                ...options.map(([word]) => editor.remove(word)),
                            ],
                        },
                    ],
                });
            }),
    },
    'cat.visible': { program: 'cat', rename: { '-A': '-vet' } },
    'curl.fail': { program: 'curl', ensure: ['--fail-with-body'], unless: ['--fail', '--write-out'] },
    'screencapture.clipboard': { program: 'screencapture', when: ['-c'], deny: "replaces the owner's clipboard", values: { instead: 'pass a file' } },
    'screencapture.interactive': { program: 'screencapture', drop: ['-i', '-W', '-U', '-P', '-M'] },
    'pnpm.patch': { program: 'pnpm', path: [['patch', 'patch-commit']], deny: 'patches a dependency in the tree', values: { instead: 'set the package option, a newer release, or the consumer tsconfig' } },
    'brew.install': {
        program: 'brew',
        path: [['install', 'reinstall', 'tap', 'upgrade']],
        decide: (brew) =>
            Array.isReadonlyArrayNonEmpty(brew.operands)
                ? [
                      {
                          subject: brew.label,
                          deny: 'outside Parametric_Forge, next switch uninstalls unlisted packages',
                          values: {
                              'one-off': 'nix run nixpkgs#<name> -- <args>',
                              'machine tool': 'Parametric_Forge Nix package or modules/darwin/homebrew/casks.nix cask',
                              'workspace tool': 'Rasm .config/mise.toml [tools] row',
                              'xcode build log': 'xcrun xcresulttool get log --type build --path <xcresult>',
                          },
                      },
                  ]
                : [],
    },
    'sdef.launch': {
        program: 'sdef',
        decide: Effect.fnUntraced(function* (sdef, { cwd, path }) {
            const bundles = Array.getSomes(sdef.operands.map(({ word }) => word.text)).map((given) => path.resolve(cwd, given));
            const plists = yield* Effect.forEach(bundles, (bundle) => execute(cwd)(['plutil', '-convert', 'json', '-o', '-', '--', path.join(bundle, 'Contents', 'Info.plist')]));
            return Array.zip(bundles, plists)
                .filter(([, { stdout }]) => Option.exists(Schema.decodeOption(InfoPlist)(stdout), ({ CFBundlePackageType = 'APPL', OSAScriptingDefinition, OSAScriptingDefinitionIsDynamic }) => CFBundlePackageType === 'APPL' && (OSAScriptingDefinition === undefined || OSAScriptingDefinitionIsDynamic === true)))
                .map(([bundle]) => ({
                    subject: `sdef ${bundle}`,
                    deny: 'launches the application, its Info.plist names no static OSAScriptingDefinition',
                    values: { instead: 'the .scriptSuite and .scriptTerminology pair or the aete .rsrc file under Contents/Resources, or the command list execute_script returns for a running instance' },
                }));
        }),
    },
    'sd.dashed': {
        program: 'sd',
        decide: (sd) =>
            sd.flags
                .filter(({ flag }) => !Option.exists(sd.usage, (usage) => Option.isSome(usage.flag(flag.spellings[0]))))
                .flatMap(({ spelled }) => Option.toArray(Option.all([spelled.node, spelled.text])))
                .map(([word, text]) =>
                    Match.value({ multiline: text === '-U' || text === '--multiline', option: /^--?[A-Za-z][\w-]*$/u.test(text) }).pipe(
                        Match.when({ multiline: true }, () => (sd.has('--across') ? { drop: [text] } : { rename: { [text]: '-A' } })),
                        Match.when({ option: true }, () => ({ subject: `sd ${text}`, deny: 'is no sd option', values: { instead: 'pass -- before a pattern that starts with -' } })),
                        Match.orElse((): Verdict<'Shell'> => ({ edit: (editor) => [editor.before(word, ['--'])] })),
                    ),
                ),
    },
    'sd.empty': { program: 'sd', decide: (sd) => (Option.contains(sd.operand(), '') ? [{ ensure: ['--preview'] }] : []) },
    'sd.across': {
        program: 'sd',
        decide: (sd) => (Option.exists(sd.operand(), (find) => find.includes('\n') || (!sd.has('--fixed-strings') && /(?<!\\)(?:\\\\)*\\n/u.test(find))) ? [{ ensure: ['--across'] }] : []),
    },
    'sd.unmatched': {
        program: 'sd',
        decide: Effect.fnUntraced(function* (sd, { invocations, cwd }) {
            const fs = yield* FileSystem.FileSystem;
            const letters = Array.fromIterable(
                Option.getOrElse(
                    Option.flatMap(Array.head(sd.values('--flags')), ({ text }) => text),
                    () => '',
                ),
            );
            const flags = Option.all(letters.map((letter) => Record.get(rgFlags, letter)));
            const paths = Option.getOrElse(Option.all(sd.arguments.effects.writes.map(({ text }) => text)), Array.empty<string>);
            const present = yield* Effect.forEach(paths, (path) => Effect.orElseSucceed(fs.exists(path), () => false));
            const settled = Array.isReadonlyArrayNonEmpty(paths) && present.every(Boolean) && !paths.some((path) => writesBefore(invocations, sd, path));
            const options = [...(sd.has('--fixed-strings') ? ['--fixed-strings'] : []), ...(sd.has('--across') ? ['--multiline'] : [])];
            const matches = yield* Option.match(
                Option.filter(Option.all([sd.operand(), flags]), () => settled),
                {
                    onNone: () => Effect.succeed(true),
                    onSome: ([find, given]) =>
                        sd.has('--fixed-strings') && Array.isReadonlyArrayEmpty(given)
                            ? Effect.map(
                                  Effect.forEach(paths, (path) => Effect.orElseSucceed(fs.readFileString(path), () => find)),
                                  (texts) => texts.some((text) => text.includes(find)),
                              )
                            : Effect.map(execute(cwd)(['rg', '--no-config', '--quiet', '--text', ...options, ...given, '--regexp', find, '--', ...paths]), ({ code }) => code !== 1),
                },
            );
            return matches ? [] : [{ subject: 'sd pattern', deny: `matches nothing in ${paths.join(' ')}`, values: { instead: 'read the current text, then match what it holds' } }];
        }),
    },
    'duckdb.stdin': {
        program: 'duckdb',
        decide: (duckdb) => (duckdb.words.some((word) => word.test(/\/dev\/stdin/u)) ? [{ ensure: ['-markdown'], unless: ['-ascii', '-box', '-column', '-csv', '-html', '-json', '-jsonlines', '-line', '-list', '-quote', '-table'] }] : []),
    },
    'hyperfine.shell': {
        program: 'hyperfine',
        decide: (hyperfine) => {
            const shells = hyperfine.flags.filter(({ flag, values }) => flag.spells('--shell') && values.some((value) => value.test(SHELL_WRAPPER)));
            const stray = hyperfine.has('-S', '-N') && hyperfine.operands.length > 1 ? hyperfine.operands.filter(({ word }) => word.test(SHELL_WRAPPER)).flatMap(({ word }) => Option.toArray(word.node)) : [];
            const scripted = hyperfine.operands.some(({ word }) => word.test(SHELL_SYNTAX));
            return [
                ...(scripted ? [{ ensure: Array.of('-S'), unless: ['-N', '--shell'] }] : []),
                ...shells.flatMap(({ spelled, values }) =>
                    Option.toArray(spelled.node).map((word): Verdict<'Shell'> => ({
                        edit: (editor) => [
                            Option.match(
                                Option.flatMap(Array.head(values), ({ node }) => node),
                                { onNone: () => editor.replace(word, ['--shell=default']), onSome: (value) => editor.replace(value, ['default']) },
                            ),
                        ],
                    })),
                ),
                ...stray.map((word): Verdict<'Shell'> => ({ edit: (editor) => [editor.remove(word)] })),
            ];
        },
    },
    'hyperfine.silenced': {
        program: 'hyperfine',
        decide: (hyperfine, { script }) => {
            const quiet = Option.toArray(hyperfine.node)
                .flatMap(({ redirs }) => redirs)
                .filter(({ op, n, word }) => {
                    const target = Option.flatMap(Option.fromNullishOr(word), (given) => script.expanded(given));
                    return ((op === RedirOperator.RdrAll || op === RedirOperator.RdrOut) && Option.contains(target, '/dev/null')) || (op === RedirOperator.DplOut && n?.value === '2' && Option.contains(target, '1'));
                });
            return (quiet.length > 1 || quiet.some(({ op }) => op === RedirOperator.RdrAll)) && !hyperfine.has('--style') ? [{ ensure: Array.make('--style', 'none') }, { edit: (editor) => quiet.map((redirect) => editor.remove(redirect)) }] : [];
        },
    },
    'hyperfine.input': {
        program: 'hyperfine',
        decide: Effect.fnUntraced(function* (hyperfine, { script, shell }) {
            const inputs = hyperfine.flags.filter(({ flag }) => flag.spells('--input'));
            const candidates = inputs.flatMap(({ spelled, values }) =>
                Option.match(
                    Option.flatMap(Array.head(values), ({ node }) => node),
                    { onNone: () => Option.toArray(spelled.node).map((word) => ({ word, joined: true })), onSome: (word) => [{ word, joined: false }] },
                ),
            );
            const moved = Array.findFirst(candidates, ({ word, joined }) => {
                const part = word.parts.at(-1);
                return part?.type === 'ProcSubst' && (word.parts.length === 1 || (joined && word.parts.length === 2 && word.parts[0]?.type === 'Lit')) ? Option.some({ word, part, joined }) : Option.none();
            });
            const written = yield* moved.pipe(
                Effect.fromOption,
                Effect.flatMap(({ part, joined }) => Effect.all([shell.script(script)`hyperfine_input=$(mktemp) && cat ${part} > "$hyperfine_input"`, joined ? shell.script(script.dialect)`--input "$hyperfine_input"` : shell.script(script.dialect)`"$hyperfine_input"`])),
                Effect.option,
            );
            const words = inputs.flatMap(({ spelled, values }) => [spelled, ...values]).flatMap(({ node }) => Option.toArray(node));
            const substituted = words.some(({ parts }) => parts.some(({ type }) => type === 'ProcSubst'));
            return Match.value({ written: Option.getOrUndefined(Option.all([written, moved, hyperfine.node])), substituted }).pipe(
                Match.when({ written: Match.defined }, ({ written: [[prepared, input], { word }, stmt] }): readonly Verdict<'Shell'>[] => [{ edit: (editor) => [editor.precede(prepared, '&&', stmt), editor.replace(word, input)] }]),
                Match.when({ substituted: true }, (): readonly Verdict<'Shell'>[] => [{ subject: 'hyperfine --input <(…)', deny: 'is read by the first run alone', values: { instead: 'write the input to a file, then pass that file to --input' } }]),
                Match.orElse(() => []),
            );
        }),
    },
    'base64.input': {
        program: 'base64',
        decide: (base64) => {
            const file = Option.flatMap(
                Array.findFirst(base64.operands, ({ roles }) => roles.includes('read')),
                ({ word }) => word.node,
            );
            const named = Option.exists(base64.usage, (usage) => Option.exists(usage.flag('-i'), (flag) => flag.spells('--input')));
            return Option.toArray(Option.filter(file, () => named && !base64.has('-i'))).map((word) => ({ edit: (editor) => [editor.before(word, ['-i'])] }));
        },
    },
    'nproc.absent': { program: 'nproc', decide: (nproc, call) => Effect.map(isInstalled(nproc, call), (installed) => (installed ? [] : rewrite(nproc, ['getconf', '_NPROCESSORS_ONLN']))) },
    'shuf.absent': {
        program: 'shuf',
        decide: Effect.fnUntraced(function* (shuf, call) {
            const { script, shell } = call;
            const installed = yield* isInstalled(shuf, call);
            const count = Option.flatMap(Array.head(shuf.values('-n')), ({ text }) => text);
            const head = yield* Effect.transposeOption(Option.map(count, (lines) => shell.script(script.dialect)`head -n ${lines}`));
            return installed || !shuf.only('-n') || shuf.has('-n') !== Option.isSome(count)
                ? []
                : [{ drop: ['-n'] }, { edit: (editor) => [...Option.toArray(shuf.head).map((word) => editor.replace(word, ['sort', '-R'])), ...Option.toArray(Option.all([head, shuf.node])).map(([taken, stmt]) => editor.follow(stmt, '|', taken))] }];
        }),
    },
    'temporary.system': {
        action: 'Shell',
        decide: (script, { invocations, path }) => {
            const written = invocations.flatMap(({ writes }) => Array.getSomes(writes.map(({ text }) => text))).filter((file) => SYSTEM_TEMPORARY.test(file));
            const words = invocations.flatMap((invocation) => invocation.words.flatMap(({ node, text }) => Option.toArray(Option.all([node, text]))));
            const targets = invocations
                .flatMap(({ node }) => Option.toArray(node))
                .flatMap(({ redirs }) => redirs.flatMap(({ word }) => Array.fromNullishOr(word)))
                .flatMap((word) => Option.toArray(Option.map(script.expanded(word), (text) => [word, text] as const)));
            const moved = Array.dedupeWith([...words, ...targets], ([left], [right]) => left === right).filter(([, text]) => SYSTEM_TEMPORARY.test(text) && written.some((file) => covers(path, file, text) || covers(path, text, file)));
            const folder = Option.map(Record.get(script.dialect.environment, 'TMPDIR'), (given) => given.replace(/\/+$/u, ''));
            return Option.toArray(Option.filter(folder, () => Array.isReadonlyArrayNonEmpty(moved))).flatMap((given) => [
                { edit: (editor) => moved.map(([word, text]) => editor.replace(word, [text.replace(SYSTEM_TEMPORARY, given)])) },
                ...Array.dedupe(moved.map(([, text]) => text)).map((text) => ({ subject: text, note: `became ${text.replace(SYSTEM_TEMPORARY, given)}: /tmp is shared by every user, later calls use that path`, once: 'call' as const })),
            ]);
        },
    },
    'pipe.status': {
        action: 'Shell',
        decide: Effect.fnUntraced(function* (script, { invocations, shell }) {
            const listed = yield* script.invocations;
            const set = script.dialect.options.pipefail || listed.some((invocation) => invocation.runs('set') && invocation.words.some((word) => word.spells('pipefail')));
            const hidden = listed.some((invocation) => invocation.source === script.source && Option.exists(invocation.stage, ({ index, count }) => index < count - 1) && invocation.leaves.some((leaf) => leaf.runs(...statuses)) && !invocations.some((next) => invocation.feeds(next) && closes(next)));
            const first = Option.filter(Array.head(script.syntax.stmts), () => hidden && !set);
            const pipefail = yield* Effect.transposeOption(Option.map(first, () => shell.script(script.dialect)`set -o pipefail`));
            return Option.toArray(Option.all([first, pipefail])).map(([stmt, command]) => ({ edit: (editor) => [editor.precede(command, ';', stmt)] }));
        }),
    },
    'zsh.special': {
        action: 'Shell',
        decide: ({ tree, dialect }) => {
            const assigned = tree.links.keys().flatMap((node) => ((node.type === 'Assign' || node.type === 'WordIter') && node.name !== null ? [node.name.value] : []));
            return Array.dedupe(assigned.filter((name) => /^\p{Ll}/u.test(name)).toArray()).flatMap((name) => {
                const kind = Option.filter(Option.fromUndefinedOr(dialect.parameters.get(name)), (given) => given.has('special') && !given.isDisjointFrom(altering));
                return Option.toArray(kind).map((given) => ({ subject: `zsh parameter ${name}`, deny: `is ${[...given].join('-')}, assigning it changes the shell itself`, values: { instead: 'rename the variable' } }));
            });
        },
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { programs };
