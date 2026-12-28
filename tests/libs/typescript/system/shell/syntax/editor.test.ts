import { assert, layer } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import type { ShellError } from '@rasm/shell/errors';
import type { Script } from '@rasm/shell/syntax/script';
import { Array, Effect, MutableRef, Option, Predicate, Redacted, Struct } from 'effect';
import type { Node, Stmt } from 'sh-syntax';
import { InstalledDialects } from '#/installed-dialects';

// --- [TYPES] ---------------------------------------------------------------------------

type Edit = Parameters<Script['edit']>[0];
type Change = { readonly name: string; readonly source: string; readonly fragment?: string; readonly edits: (editor: Parameters<Edit>[0], locate: ReturnType<typeof find>, fragment: Script) => ReturnType<Edit> };

// --- [FIXTURES] ------------------------------------------------------------------------

const find =
    (script: Script) =>
    <T extends Node['type']>(type: T, target: string | number) => {
        const nodes = script.tree.nodes(type);
        return Predicate.isNumber(target) ? Array.getUnsafe(nodes, target) : Option.getOrThrow(Array.findFirst(nodes, (node) => script.source.slice(script.tree.sourceIndex(node.start), script.tree.sourceIndex(node.end)) === target));
    };

// --- [TESTS] ---------------------------------------------------------------------------

layer(InstalledDialects.layer, { excludeTestServices: true })('editor', (it) => {
    // --- [REPLACEMENT]

    it.effect.each<Change & { readonly args: readonly (readonly string[])[]; readonly input?: string; readonly remote?: boolean; readonly output?: string }>([
        {
            name: 'keeps part delimiters and replaces whole words including their quotes',
            source: `rec 'single' "double" "whole"`,
            edits: (editor, locate) => [editor.replace(locate('SglQuoted', "'single'"), ['one two']), editor.replace(locate('DblQuoted', '"double"'), ['three four']), editor.replace(locate('Word', '"whole"'), ['five'])],
            output: `rec 'one two' "three four" five`,
            args: [['one two', 'three four', 'five']],
        },
        { name: 'replaces adjacent words', source: 'rec a -o out b; rec c', edits: (editor, locate) => [editor.replace([locate('Word', '-o'), locate('Word', 'out')], ['--x', "it's two words"])], args: [['a', '--x', "it's two words", 'b'], ['c']] },
        { name: 'inserts after a word', source: 'rec a b', edits: (editor, locate) => [editor.after(locate('Word', 'a'), ['{a,b}'])], args: [['a', '{a,b}', 'b']] },
        { name: 'spells a reserved word after the program as an argument', source: 'rec a', edits: (editor, locate) => [editor.after(locate('Word', 'rec'), ['if'])], output: 'rec if a', args: [['if', 'a']] },
        { name: 'inserts before the program', source: 'rec a', edits: (editor, locate) => [editor.before(locate('Word', 'rec'), ['rec', 'pre'])], args: [['pre', 'rec', 'a']] },
        { name: 'replaces inside double quotes', source: 'rec "pre $x post"', edits: (editor, locate) => [editor.replace(locate('ParamExp', '$x'), ['a"$b\\'])], args: [[String.raw`pre a"$b\ post`]] },
        { name: 'replaces inside a heredoc body', source: 'rec <<EOF\nline $x end\nEOF\nrec after', edits: (editor, locate) => [editor.replace(locate('Lit', 'line '), [String.raw`two \ `])], args: [[], ['after']], input: 'two \\  end\n' },
        { name: 'keeps a redirect between multibyte words replaced by one argument', source: 'rec 𝄞 a <<<in é c', edits: (editor, locate) => [editor.replace([locate('Word', 'a'), locate('Word', 'é')], ['new'])], args: [['𝄞', 'new', 'c']], input: 'in\n' },
        { name: 'removes a flag and its value', source: 'rec a -o out b', edits: (editor, locate) => [editor.remove([locate('Word', '-o'), locate('Word', 'out')])], args: [['a', 'b']] },
        { name: 'removes an assignment', source: `Y=1 /bin/sh -c 'rec "$Y"'`, edits: (editor, locate) => [editor.remove(locate('Assign', 'Y=1'))], args: [['']] },
        { name: 'removes a redirect', source: 'rec a <<<in', edits: (editor, locate) => [editor.remove(locate('Redirect', '<<<in'))], args: [['a']] },
        { name: 'removes a wrapper', source: 'wrap rec y', edits: (editor, locate) => [editor.remove(locate('Word', 'wrap'))], args: [['y']] },
        { name: 'removes a wrapper before a command its variable names', source: 'c=rec; wrap "$c" y', edits: (editor, locate) => [editor.remove(locate('Word', 'wrap'))], args: [['y']] },
        { name: 'keeps an assigned command’s ordinary operand literal', source: 'cmd=rec; "$cmd" old', edits: (editor, locate) => [editor.replace(locate('Word', 'old'), ['rec new'])], args: [['rec new']] },
        { name: 'removes a statement and its trailing comment', source: 'rec one; rec two # note\nrec three', edits: (editor, locate) => [editor.remove(locate('Stmt', 'rec two'))], args: [['one'], ['three']] },
        { name: 'removes a command with its heredoc body', source: 'rec one; rec two <<EOF\nbody\nEOF\nrec three', edits: (editor, locate) => [editor.remove(locate('Stmt', 'rec two <<EOF\nbody\nEOF'))], args: [['one'], ['three']] },
        { name: 'removes the delimiter of an empty heredoc', source: 'rec one; rec two <<EOF\nEOF\nrec three', edits: (editor, locate) => [editor.remove(locate('Stmt', 1))], output: 'rec one;\nrec three', args: [['one'], ['three']] },
        { name: 'removes a command from a binary list', source: 'rec four && rec five && rec six', edits: (editor, locate) => [editor.remove(locate('Stmt', 'rec five'))], args: [['four'], ['six']] },
        { name: 'removes the only statement of a block', source: 'if true; then rec old; fi; rec next', edits: (editor, locate) => [editor.remove(locate('Stmt', 'rec old;'))], args: [['next']] },
        {
            name: 'orders reverse edits and applies a duplicate insertion once',
            source: 'rec 𝄞 a b',
            edits: (editor, locate) => [editor.replace(locate('Word', 'b'), ['two']), editor.after(locate('Word', 'a'), ['mid']), editor.after(locate('Word', 'a'), ['mid']), editor.replace(locate('Word', '𝄞'), ['one'])],
            args: [['one', 'a', 'mid', 'two']],
        },
        { name: 'replaces a word with the words of a script', source: 'rec old tail', fragment: '"$X" more', edits: (editor, locate, fragment) => [editor.replace(locate('Word', 'old'), fragment)], args: [['value with spaces', 'more', 'tail']] },
        { name: 'replaces a command with a whole script', source: 'true && rec b', fragment: 'rec x; rec y', edits: (editor, locate, fragment) => [editor.replaceCommand(locate('Stmt', 'rec b'), fragment)], args: [['x'], ['y']] },
        { name: 'keeps a whole replacement under a false condition', source: 'false && rec b; rec after', fragment: 'rec x; rec y', edits: (editor, locate, fragment) => [editor.replaceCommand(locate('Stmt', 'rec b'), fragment)], args: [['after']] },
        { name: 'precedes a command under a false condition', source: 'false && rec c; rec after', fragment: 'rec p', edits: (editor, locate, fragment) => [editor.before(locate('Stmt', 'rec c'), ';', fragment)], args: [['after']] },
        { name: 'precedes a command with an alternative under a false condition', source: 'false && rec e; rec after', fragment: 'rec p', edits: (editor, locate, fragment) => [editor.before(locate('Stmt', 'rec e'), '||', fragment)], args: [['after']] },
        { name: 'replaces a command beside a pending heredoc', source: 'rec <<EOF; rec old\nbody\nEOF\n', fragment: 'rec new', edits: (editor, locate, fragment) => [editor.replaceCommand(locate('Stmt', 'rec old'), fragment)], args: [[], ['new']], input: 'body\n' },
        { name: 'replaces a command with an empty heredoc after a pending body', source: 'rec <<EOF; rec old <<rec\nbody\nEOF\nrec\nrec after', fragment: 'rec new', edits: (editor, locate, fragment) => [editor.replaceCommand(locate('Stmt', 1), fragment)], args: [[], ['new'], ['after']], input: 'body\n' },
        { name: 'precedes a list as one', source: 'false || rec c; rec after', fragment: 'false', edits: (editor, locate, fragment) => [editor.before(locate('Stmt', 'false || rec c;'), '&&', fragment)], args: [['after']] },
        { name: 'pipes a list as one', source: 'false && true; rec after', fragment: 'rec piped', edits: (editor, locate, fragment) => [editor.after(locate('Stmt', 'false && true;'), '|', fragment)], args: [['piped'], ['after']] },
        { name: 'pipes a negated command as one', source: '! rec a', fragment: 'rec b', edits: (editor, locate, fragment) => [editor.after(locate('Stmt', '! rec a'), '|', fragment)], args: [['a'], ['b']] },
        { name: 'follows a command with a whole conditional script', source: 'false\nrec d', fragment: 'rec x; rec y', edits: (editor, locate, fragment) => [editor.after(locate('Stmt', 'false'), '&&', fragment)], args: [['d']] },
        ...[
            { word: "'rec 𝄞 c'", fragment: 'rec 𝄞 c', target: 'c', prefix: ['𝄞'] },
            { word: `"X='split words'; rec é \\$X d"`, fragment: "X='split words'; rec é $X d", target: 'd', prefix: ['é', 'split', 'words'] },
        ].map(({ word, fragment, target, prefix }): Change & { readonly remote: boolean; readonly args: string[][] } => ({
            name: `requotes a nested replacement inside ${word}`,
            source: `ssh h ${word}`,
            fragment,
            remote: true,
            edits: (editor, locate, inner) => [editor.editNested(locate('Word', word), inner, (inside) => [inside.replace(find(inner)('Word', target), ['it\'s "quoted"'])])],
            args: [[...prefix, 'it\'s "quoted"']],
        })),
    ])(
        '$name in Bash and Zsh',
        Effect.fnUntraced(function* ({ source, fragment, remote, output, edits, args, input = '' }) {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const environment = remote === true ? yield* installedShell.ssh : { X: 'value with spaces' };
            const expected = args.map((words, index) => ({ args: [...words], input: index === 0 ? input : '' }));
            yield* Effect.forEach(
                [standard.bash, standard.zsh],
                Effect.fnUntraced(function* (dialect) {
                    const script = yield* shell.parse(source, { dialect });
                    const replacement = fragment === undefined ? script : yield* shell.parse(fragment, { dialect: remote === true ? standard.sh : dialect });
                    const edited = yield* script.edit((editor) => edits(editor, find(script), replacement));
                    const { exit, records } = yield* installedShell.run(edited.argv(), environment);
                    assert.deepStrictEqual([exit, records.map(Struct.pick(['args', 'input'])), output === undefined ? undefined : edited.source], [0, expected, output], dialect.binary);
                }),
                { discard: true },
            );
        }),
    );

    // --- [REFUSALS]

    it.effect.each<Change & Omit<Extract<ShellError['reason'], { readonly _tag: 'Edit' }>, '_tag'>>([
        { name: 'an operand of an assigned eval command', source: 'cmd=eval; "$cmd" old', edits: (editor, locate) => [editor.replace(locate('Word', 'old'), ['rec new'])], offset: 17, kind: 'Position' },
        { name: 'an operand that one branch evaluates', source: 'rec && cmd=eval || cmd=rec; "$cmd" old', edits: (editor, locate) => [editor.replace(locate('Word', 'old'), ['rec new'])], offset: 35, kind: 'Position' },
        { name: 'an unreachable eval operand', source: 'false && eval old', edits: (editor, locate) => [editor.replace(locate('Word', 'old'), ['rec new'])], offset: 14, kind: 'Position' },
        { name: 'two edits of one word', source: 'rec a', edits: (editor, locate) => [editor.replace(locate('Word', 'a'), ['b']), editor.replace(locate('Word', 'a'), ['c'])], offset: 4, kind: 'Overlap' },
        { name: 'a nested eval operand', source: "ssh h 'eval old'", fragment: 'eval old', edits: (editor, locate, inner) => [editor.editNested(locate('Word', "'eval old'"), inner, (inside) => [inside.replace(find(inner)('Word', 'old'), ['new'])])], offset: 5, kind: 'Position' },
        {
            name: 'an operand made executable by a second nested edit',
            source: "ssh h 'rec old'",
            fragment: 'rec old',
            edits: (editor, locate, inner) => ['rec', 'old'].map((name) => editor.editNested(locate('Word', "'rec old'"), inner, (inside) => [inside.replace(find(inner)('Word', name), [name === 'rec' ? 'eval' : 'new'])])),
            offset: 4,
            kind: 'Position',
        },
        {
            name: 'a direct script operand edit matching an earlier nested replacement',
            source: "ssh h 'old'",
            fragment: 'old',
            edits: (editor, locate, inner) => [editor.editNested(locate('Word', "'old'"), inner, (inside) => [inside.replace(find(inner)('Word', 'old'), ['new'])]), editor.replace(locate('SglQuoted', "'old'"), ['new'])],
            offset: 6,
            kind: 'Position',
        },
        { name: 'a heredoc body holding its delimiter', source: "rec <<'EOF'\nline\nEOF\n", edits: (editor, locate) => [editor.replace(locate('Lit', 'line\nEOF'), ['x\nEOF\n'])], offset: 12, kind: 'Delimiter' },
        { name: 'removal of the only loop condition', source: 'while rec a; do :; done', edits: (editor, locate) => [editor.remove(locate('Stmt', 'rec a;'))], offset: 6, kind: 'Position' },
        { name: 'removal of words across a redirect', source: 'rec a <<<in b', edits: (editor, locate) => [editor.remove([locate('Word', 'a'), locate('Word', 'b')])], offset: 4, kind: 'Position' },
        { name: 'an invalid variable name', source: 'rec a', edits: (editor, locate) => [editor.assign(locate('Stmt', 'rec a'), 'bad name', 'v')], offset: 0, kind: 'Value' },
        { name: 'an assignment on a compound command', source: 'if true; then rec a; fi', edits: (editor, locate) => [editor.assign(locate('Stmt', 'if true; then rec a; fi'), 'X', 'v')], offset: 0, kind: 'Position' },
        { name: 'a newline before a pending heredoc body', source: 'rec <<EOF; rec old\nbody\nEOF\n', fragment: 'rec x\nrec y', edits: (editor, locate, fragment) => [editor.replaceCommand(locate('Stmt', 'rec old'), fragment)], offset: 11, kind: 'Position' },
    ])(
        'refuses $name as $kind at offset $offset',
        Effect.fnUntraced(function* ({ source, fragment, edits, offset, kind }) {
            const { shell, standard } = yield* InstalledDialects;
            const script = yield* shell.parse(source, { dialect: standard.bash });
            const replacement = fragment === undefined ? script : yield* shell.parse(fragment, { dialect: standard.bash });
            const { reason } = yield* Effect.flip(script.edit((editor) => edits(editor, find(script), replacement)));
            assert.deepStrictEqual(reason, { _tag: 'Edit', offset, kind });
        }),
    );

    it.effect(
        'assigns through a local statement and refuses edits through foreign syntax',
        Effect.fnUntraced(function* () {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const command = `/bin/sh -c 'rec "$V"'`;
            const source = `rec 𝄞; ${command}`;
            const [script, other] = yield* Effect.all([shell.parse(source, { dialect: standard.bash }), shell.parse(source, { dialect: standard.bash })]);
            const assign =
                (target: Stmt): Edit =>
                (editor) => [editor.assign(target, 'V', "two 'words'")];
            const local = find(script);
            const foreign = find(other);
            const stmt = foreign('Stmt', command);
            const [edited, ...refusals] = yield* Effect.all([
                script.edit(assign(local('Stmt', command))),
                Effect.flip(script.edit(assign(stmt))),
                Effect.flip(script.edit((editor) => [editor.after(stmt, ';', other)])),
                Effect.flip(script.edit((editor) => [editor.replace([local('Word', '/bin/sh'), foreign('Word', '-c')], ['rec'])])),
            ]);
            const { exit, records } = yield* installedShell.run(edited.argv());
            assert.deepStrictEqual(refusals.map(Struct.get('reason')), Array.replicate({ _tag: 'Edit', offset: source.indexOf(command), kind: 'Position' } as const, 3));
            assert.strictEqual(script.source, source);
            assert.deepStrictEqual([exit, records.map(Struct.get('args'))], [0, [['𝄞'], ["two 'words'"]]]);
        }),
    );

    it.effect.each(['rec old', 'rec two'])(
        'refuses to replay a replacement on a separate parse of %s or its enclosing word',
        Effect.fnUntraced(function* (source) {
            const { shell, standard } = yield* InstalledDialects;
            const parse = (text: string) => shell.parse(text, { dialect: standard.bash });
            const [original, other, outer] = yield* Effect.all([parse('rec old'), parse(source), parse(`ssh h '${source}'`)]);
            const edits = MutableRef.make<ReturnType<Edit>>([]);
            const changed = yield* original.edit((editor) => MutableRef.setAndGet(edits, [editor.replace(find(original)('Word', 'old'), ['new'])]));
            const saved = () => MutableRef.get(edits);
            const replay = [other.edit(saved), outer.edit((editor) => [editor.editNested(find(outer)('Word', `'${source}'`), other, saved)])];
            const results = yield* Effect.forEach(replay, (edit) => Effect.match(edit, { onFailure: Struct.get('reason'), onSuccess: Struct.get('source') }));
            assert.strictEqual(changed.source, 'rec new');
            assert.deepStrictEqual(results, Array.replicate({ _tag: 'Edit', offset: 4, kind: 'Position' } as const, 2));
        }),
    );

    // --- [COMMANDS]

    it.effect(
        'follows an asynchronous command without making the shell wait for it',
        Effect.fnUntraced(function* () {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const [script, next] = yield* Effect.all([shell.parse('rec a & rec b; wait', { dialect: standard.bash }), shell.parse('rec next', { dialect: standard.bash })]);
            const edited = yield* script.edit((editor) => [editor.after(find(script)('Stmt', 'rec a &'), ';', next)]);
            const [calls, { records }] = yield* Effect.all([edited.invocations, installedShell.run(edited.argv())]);
            const observed = calls.filter((call) => call.runs('rec')).map((call) => [Option.getOrNull(call.operand()), call.background]);
            assert.deepStrictEqual(observed, [
                ['a', true],
                ['next', false],
                ['b', false],
            ]);
            assert.sameDeepMembers(records.map(Struct.get('args')), [['a'], ['next'], ['b']]);
        }),
    );

    it.effect(
        'requotes a word that becomes the command, so the shell runs it instead of assigning',
        Effect.fnUntraced(function* () {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const script = yield* shell.parse('wrap x=1', { dialect: standard.bash });
            const edited = yield* script.edit((editor) => [editor.remove(find(script)('Word', 'wrap'))]);
            const { exit } = yield* installedShell.run(edited.argv());
            assert.deepStrictEqual([edited.tree.nodes('Assign'), edited.tree.nodes('Word').map((word) => edited.expand(word).text), exit], [[], [Option.some('x=1')], 127]);
        }),
    );

    // --- [REDACTION]

    it.effect(
        'keeps tab stripping and redaction in a nested heredoc edit',
        Effect.fnUntraced(function* () {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const [script, inner] = yield* Effect.all([shell.parse("rec <<-'EOF'\n\trec old\n\tEOF\n", { dialect: standard.bash }), shell.parse('rec old\n', { dialect: standard.bash })]);
            const edited = yield* script.edit((editor) => [editor.editNested(find(script)('Word', '\trec old\n\tEOF'), inner, (inside) => [inside.replace(find(inner)('Word', 'old'), [Redacted.make('sample', { label: 'example' })])])]);
            const { records } = yield* installedShell.run(edited.argv());
            assert.deepStrictEqual(records.map(Struct.pick(['args', 'input'])), [{ args: [], input: 'rec sample\n' }]);
            assert.strictEqual(edited.toString(), "rec <<-'EOF'\n\trec <redacted:example>\n\tEOF\n");
        }),
    );

    it.effect(
        'keeps a redacted argument redacted when plain text replaces it',
        Effect.fnUntraced(function* () {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const script = yield* shell.script(standard.bash)`rec é ${Redacted.make('old', { label: 'example' })} visible`;
            const edited = yield* script.edit((editor) => [editor.replace(find(script)('Word', 'old'), ['new']), editor.replace(find(script)('Word', 'é'), ['𝄞 long'])]);
            const argv = edited.argv();
            const { exit, records } = yield* installedShell.run(argv);
            assertTrue(Redacted.isRedacted(argv[2]));
            assert.deepStrictEqual([exit, records.map(Struct.get('args')), edited.toString().match(/<redacted:example>/gv)], [0, [['𝄞 long', 'new', 'visible']], ['<redacted:example>']]);
            assert.notInclude(edited.toString(), 'new');
        }),
    );
});
