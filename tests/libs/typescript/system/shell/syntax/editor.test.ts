import { assert, layer } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Shell } from '@rasm/shell/shell';
import type { Editor } from '@rasm/shell/syntax/editor';
import type { Script } from '@rasm/shell/syntax/script';
import { Array, Effect, Option, Redacted, Struct } from 'effect';
import type { Node } from 'sh-syntax';
import { InstalledDialects } from '#/installed-dialects';
import { InstalledShell } from '#/installed-shell';

// --- [OPERATIONS] ----------------------------------------------------------------------

const find =
    (script: Script) =>
    <T extends Node['type']>(type: T, text: string) =>
        Option.getOrThrow(Array.findFirst(script.tree.nodes(type), (node) => script.source.slice(script.tree.sourceIndex(node.start), script.tree.sourceIndex(node.end)) === text));

// --- [TESTS] ---------------------------------------------------------------------------

layer(InstalledDialects.layer, { excludeTestServices: true })('editor', (it) => {
    it.effect.each<{ readonly name: string; readonly source: string; readonly fragment?: string; readonly edits: (editor: Editor, locate: ReturnType<typeof find>, fragment: Script) => readonly ReturnType<Editor['replace']>[]; readonly args: readonly (readonly string[])[]; readonly input?: string }>([
        { name: 'replaces adjacent words', source: 'rec a -o out b; rec c', edits: (editor, locate) => [editor.replace([locate('Word', '-o'), locate('Word', 'out')], ['--x', "it's two words"])], args: [['a', '--x', "it's two words", 'b'], ['c']] },
        { name: 'inserts after a word', source: 'rec a b', edits: (editor, locate) => [editor.after(locate('Word', 'a'), ['{a,b}'])], args: [['a', '{a,b}', 'b']] },
        { name: 'inserts before the program', source: 'rec a', edits: (editor, locate) => [editor.before(locate('Word', 'rec'), ['rec', 'pre'])], args: [['pre', 'rec', 'a']] },
        { name: 'replaces inside double quotes', source: 'rec "pre $x post"', edits: (editor, locate) => [editor.replace(locate('ParamExp', '$x'), ['a"$b\\'])], args: [[String.raw`pre a"$b\ post`]] },
        { name: 'replaces inside a heredoc body', source: 'rec <<EOF\nline $x end\nEOF\nrec after', edits: (editor, locate) => [editor.replace(locate('Lit', 'line '), [String.raw`two \ `])], args: [[], ['after']], input: 'two \\  end\n' },
        { name: 'keeps a redirect between replaced words', source: 'rec a <<<in b c', edits: (editor, locate) => [editor.replace([locate('Word', 'a'), locate('Word', 'b')], ['new'])], args: [['new', 'c']], input: 'in\n' },
        { name: 'assigns a value on a command', source: '/bin/sh -c \'rec "$V"\'; rec after', edits: (editor, locate) => [editor.assign(locate('Stmt', '/bin/sh -c \'rec "$V"\';'), 'V', "x 'y'")], args: [["x 'y'"], ['after']] },
        { name: 'removes a flag and its value', source: 'rec a -o out b', edits: (editor, locate) => [editor.remove([locate('Word', '-o'), locate('Word', 'out')])], args: [['a', 'b']] },
        { name: 'removes an assignment', source: `Y=1 /bin/sh -c 'rec "$Y"'`, edits: (editor, locate) => [editor.remove(locate('Assign', 'Y=1'))], args: [['']] },
        { name: 'removes a redirect', source: 'rec a <<<in', edits: (editor, locate) => [editor.remove(locate('Redirect', '<<<in'))], args: [['a']] },
        { name: 'removes a wrapper', source: 'wrap rec y', edits: (editor, locate) => [editor.remove(locate('Word', 'wrap'))], args: [['y']] },
        { name: 'removes a wrapper before a command its variable names', source: 'c=rec; wrap "$c" y', edits: (editor, locate) => [editor.remove(locate('Word', 'wrap'))], args: [['y']] },
        { name: 'removes a statement and its trailing comment', source: 'rec one; rec two # note\nrec three', edits: (editor, locate) => [editor.remove(locate('Stmt', 'rec two'))], args: [['one'], ['three']] },
        { name: 'removes a command with its heredoc body', source: 'rec one; rec two <<EOF\nbody\nEOF\nrec three', edits: (editor, locate) => [editor.remove(locate('Stmt', 'rec two <<EOF\nbody\nEOF'))], args: [['one'], ['three']] },
        { name: 'removes a command from a binary list', source: 'rec four && rec five && rec six', edits: (editor, locate) => [editor.remove(locate('Stmt', 'rec five'))], args: [['four'], ['six']] },
        { name: 'removes the only statement of a block', source: 'if true; then rec old; fi; rec next', edits: (editor, locate) => [editor.remove(locate('Stmt', 'rec old;'))], args: [['next']] },
        { name: 'merges identical insertions', source: 'rec a b', edits: (editor, locate) => [editor.after(locate('Word', 'a'), ['mid']), editor.after(locate('Word', 'a'), ['mid'])], args: [['a', 'mid', 'b']] },
        { name: 'applies edits given last to first', source: 'rec a b', edits: (editor, locate) => [editor.replace(locate('Word', 'b'), ['two']), editor.replace(locate('Word', 'a'), ['one'])], args: [['one', 'two']] },
        { name: 'replaces a word with the words of a script', source: 'rec old tail', fragment: '"$X" more', edits: (editor, locate, fragment) => [editor.replace(locate('Word', 'old'), fragment)], args: [['value with spaces', 'more', 'tail']] },
        { name: 'replaces a command with a whole script', source: 'true && rec b', fragment: 'rec x; rec y', edits: (editor, locate, fragment) => [editor.replaceCommand(locate('Stmt', 'rec b'), fragment)], args: [['x'], ['y']] },
        { name: 'keeps a whole replacement under a false condition', source: 'false && rec b; rec after', fragment: 'rec x; rec y', edits: (editor, locate, fragment) => [editor.replaceCommand(locate('Stmt', 'rec b'), fragment)], args: [['after']] },
        { name: 'precedes a command under a false condition', source: 'false && rec c; rec after', fragment: 'rec p', edits: (editor, locate, fragment) => [editor.precede(locate('Stmt', 'rec c'), ';', fragment)], args: [['after']] },
        { name: 'precedes a command with an alternative under a false condition', source: 'false && rec e; rec after', fragment: 'rec p', edits: (editor, locate, fragment) => [editor.precede(locate('Stmt', 'rec e'), '||', fragment)], args: [['after']] },
        { name: 'replaces a command beside a pending heredoc', source: 'rec <<EOF; rec old\nbody\nEOF\n', fragment: 'rec new', edits: (editor, locate, fragment) => [editor.replaceCommand(locate('Stmt', 'rec old'), fragment)], args: [[], ['new']], input: 'body\n' },
        { name: 'precedes a list as one', source: 'false || rec c; rec after', fragment: 'false', edits: (editor, locate, fragment) => [editor.precede(locate('Stmt', 'false || rec c;'), '&&', fragment)], args: [['after']] },
        { name: 'pipes a list as one', source: 'false && true; rec after', fragment: 'rec piped', edits: (editor, locate, fragment) => [editor.follow(locate('Stmt', 'false && true;'), '|', fragment)], args: [['piped'], ['after']] },
        { name: 'pipes a negated command as one', source: '! rec a', fragment: 'rec b', edits: (editor, locate, fragment) => [editor.follow(locate('Stmt', '! rec a'), '|', fragment)], args: [['a'], ['b']] },
        { name: 'follows a command with a whole conditional script', source: 'false\nrec d', fragment: 'rec x; rec y', edits: (editor, locate, fragment) => [editor.follow(locate('Stmt', 'false'), '&&', fragment)], args: [['d']] },
    ])(
        '$name in bash and zsh as their real shells run it',
        Effect.fnUntraced(function* ({ source, fragment = ':', edits, args, input = '' }) {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const runs = yield* Effect.forEach(
                [standard.bash, standard.zsh],
                Effect.fnUntraced(function* (dialect) {
                    const [script, replacement] = yield* Effect.all([shell.parse(source, { dialect }), shell.parse(fragment, { dialect })]);
                    const edited = yield* script.edit((editor) => edits(editor, find(script), replacement));
                    const { exit, records } = yield* installedShell.run(edited.argv(), { X: 'value with spaces' });
                    return { exit, args: records.map(Struct.get('args')), input: records.map(Struct.get('input')).join('') };
                }),
            );
            assert.deepStrictEqual<unknown>(runs, Array.replicate({ exit: 0, args, input }, 2));
        }),
    );

    it.effect.each([
        { source: "ssh h 'rec b c'", nested: 'rec b c', word: "'rec b c'", target: 'c', expected: ['b', 'it\'s "quoted"'] },
        { source: 'ssh h "rec d"', nested: 'rec d', word: '"rec d"', target: 'd', expected: ['it\'s "quoted"'] },
    ])(
        'requotes a nested replacement inside $word in bash and zsh',
        Effect.fnUntraced(function* ({ source, nested, word, target, expected }) {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const inner = yield* shell.parse(nested, { dialect: standard.sh });
            const runs = yield* Effect.forEach(
                [standard.bash, standard.zsh],
                Effect.fnUntraced(function* (dialect) {
                    const script = yield* shell.parse(source, { dialect });
                    const edited = yield* script.edit((editor) => [editor.editNested(find(script)('Word', word), inner, (inside) => inside.replace(find(inner)('Word', target), ['it\'s "quoted"']))]);
                    const { exit, records } = yield* installedShell.run(edited.argv());
                    return { exit, args: records.map(Struct.get('args')) };
                }),
            );
            assert.deepStrictEqual<unknown>(runs, Array.replicate({ exit: 0, args: [expected] }, 2));
        }),
    );

    it.effect.each<{ readonly name: string; readonly source: string; readonly fragment?: string; readonly edits: (editor: Editor, locate: ReturnType<typeof find>, fragment: Script) => readonly ReturnType<Editor['replace']>[]; readonly offset: number; readonly kind: string }>([
        { name: 'two edits of one word', source: 'rec a', edits: (editor, locate) => [editor.replace(locate('Word', 'a'), ['b']), editor.replace(locate('Word', 'a'), ['c'])], offset: 4, kind: 'Overlap' },
        { name: 'a heredoc body holding its delimiter', source: "rec <<'EOF'\nline\nEOF\n", edits: (editor, locate) => [editor.replace(locate('Lit', 'line\nEOF'), ['x\nEOF\n'])], offset: 12, kind: 'Delimiter' },
        { name: 'removal of the only loop condition', source: 'while rec a; do :; done', edits: (editor, locate) => [editor.remove(locate('Stmt', 'rec a;'))], offset: 6, kind: 'Position' },
        { name: 'removal of words across a redirect', source: 'rec a <<<in b', edits: (editor, locate) => [editor.remove([locate('Word', 'a'), locate('Word', 'b')])], offset: 4, kind: 'Position' },
        { name: 'an invalid variable name', source: 'rec a', edits: (editor, locate) => [editor.assign(locate('Stmt', 'rec a'), 'bad name', 'v')], offset: 0, kind: 'Value' },
        { name: 'an assignment on a compound command', source: 'if true; then rec a; fi', edits: (editor, locate) => [editor.assign(locate('Stmt', 'if true; then rec a; fi'), 'X', 'v')], offset: 0, kind: 'Position' },
        { name: 'a newline before a pending heredoc body', source: 'rec <<EOF; rec old\nbody\nEOF\n', fragment: 'rec x\nrec y', edits: (editor, locate, fragment) => [editor.replaceCommand(locate('Stmt', 'rec old'), fragment)], offset: 11, kind: 'Position' },
    ])(
        'refuses $name as $kind at offset $offset',
        Effect.fnUntraced(function* ({ source, fragment = ':', edits, offset, kind }) {
            const [shell, { standard }] = yield* Effect.all([Shell, InstalledDialects]);
            const [script, replacement] = yield* Effect.all([shell.parse(source, { dialect: standard.bash }), shell.parse(fragment, { dialect: standard.bash })]);
            const { reason } = yield* Effect.flip(script.edit((editor) => edits(editor, find(script), replacement)));
            assert.deepStrictEqual<unknown>(reason, { _tag: 'Edit', offset, kind });
        }),
    );

    it.effect(
        'follows an asynchronous command without making the shell wait for it',
        Effect.fnUntraced(function* () {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const [script, next] = yield* Effect.all([shell.parse('rec a & rec b; wait', { dialect: standard.bash }), shell.parse('rec next', { dialect: standard.bash })]);
            const edited = yield* script.edit((editor) => [editor.follow(find(script)('Stmt', 'rec a &'), ';', next)]);
            const [calls, { records }] = yield* Effect.all([edited.invocations, installedShell.run(edited.argv())]);
            assert.deepStrictEqual(
                calls.filter((call) => call.runs('rec')).map((call) => [Option.getOrNull(call.operand()), call.background]),
                [
                    ['a', true],
                    ['next', false],
                    ['b', false],
                ],
            );
            assert.sameDeepMembers(records.map(Struct.get('args')), [['a'], ['next'], ['b']]);
        }),
    );

    it.effect(
        'requotes a word that becomes the command, so the shell runs it instead of assigning',
        Effect.fnUntraced(function* () {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const script = yield* shell.parse('wrap x=1', { dialect: standard.bash });
            const edited = yield* script.edit((editor) => [editor.remove(find(script)('Word', 'wrap'))]);
            const { exit } = yield* installedShell.run(edited.argv());
            assert.deepStrictEqual([edited.tree.nodes('Assign'), edited.tree.nodes('Word').map((word) => edited.expand(word).text), exit], [[], [Option.some('x=1')], 127]);
        }),
    );

    it.effect(
        'keeps tab stripping and redaction in a nested heredoc edit',
        Effect.fnUntraced(function* () {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const [script, inner] = yield* Effect.all([shell.parse("rec <<-'EOF'\n\trec old\n\tEOF\n", { dialect: standard.bash }), shell.parse('rec old\n', { dialect: standard.bash })]);
            const edited = yield* script.edit((editor) => [editor.editNested(find(script)('Word', '\trec old\n\tEOF'), inner, (inside) => inside.replace(find(inner)('Word', 'old'), [Redacted.make('sample', { label: 'example' })]))]);
            const { records } = yield* installedShell.run(edited.argv());
            assert.deepStrictEqual(records.map(Struct.pick(['args', 'input'])), [{ args: [], input: 'rec sample\n' }]);
            assert.strictEqual(edited.toString(), "rec <<-'EOF'\n\trec <redacted:example>\n\tEOF\n");
        }),
    );

    it.effect(
        'keeps a redacted argument redacted when plain text replaces it',
        Effect.fnUntraced(function* () {
            const [shell, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const script = yield* shell.script(standard.bash)`rec ${Redacted.make('old', { label: 'example' })} visible`;
            const edited = yield* script.edit((editor) => [editor.replace(find(script)('Word', 'old'), ['new'])]);
            const { records } = yield* installedShell.run(edited.argv());
            assert.deepStrictEqual(records.map(Struct.get('args')), [['new', 'visible']]);
            assert.strictEqual(edited.toString(), 'rec <redacted:example> visible');
            assertTrue(Redacted.isRedacted(edited.argv()[2]));
        }),
    );
});
