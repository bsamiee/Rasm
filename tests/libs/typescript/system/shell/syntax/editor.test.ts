import { assert, it } from '@effect/vitest';
import { Shell } from '@rasm/shell/shell';
import type { Editor } from '@rasm/shell/syntax/editor';
import type { Script } from '@rasm/shell/syntax/script';
import { Array, Effect, Layer, Option, Redacted, Struct } from 'effect';
import type { Node } from 'sh-syntax';
import { Dialects } from '#/installed-dialects';
import { Oracle } from '#/recorded-execution';

// --- [TYPES] ---------------------------------------------------------------------------

type Found = <T extends Node['type']>(type: T, written: string) => Extract<Node, { readonly type: T }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const finder =
    (script: Script): Found =>
    (type, written) =>
        Option.getOrThrow(Array.findFirst(script.tree.nodes(type), (node) => script.source.slice(script.tree.located(node.start), script.tree.located(node.end)) === written));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Layer.effectContext(Dialects.open), { excludeTestServices: true })('edits', (suite) => {
    suite.effect.each([
        ...Array.cartesianWith(
            ['bash', 'zsh'] as const,
            [
                {
                    name: 'replace adjacent words',
                    source: 'rec a -o out b; rec c',
                    edit: (at: Found, editor: Editor) => editor.replace([at('Word', '-o'), at('Word', 'out')], ['--x', "it's two words"]),
                    promised: [
                        { args: ['a', '--x', "it's two words", 'b'], input: '' },
                        { args: ['c'], input: '' },
                    ],
                },
                { name: 'insert after a word', source: 'rec a b', edit: (at: Found, editor: Editor) => editor.after(at('Word', 'a'), ['{a,b}']), promised: [{ args: ['a', '{a,b}', 'b'], input: '' }] },
                { name: 'insert before program', source: 'rec a', edit: (at: Found, editor: Editor) => editor.before(at('Word', 'rec'), ['rec', 'pre']), promised: [{ args: ['pre', 'rec', 'a'], input: '' }] },
                { name: 'replace inside double quotes', source: 'rec "pre $x post"', edit: (at: Found, editor: Editor) => editor.replace(at('ParamExp', '$x'), ['a"$b\\']), promised: [{ args: [String.raw`pre a"$b\ post`], input: '' }] },
                {
                    name: 'replace inside a heredoc body',
                    source: 'rec <<EOF\nline $x end\nEOF\nrec after',
                    edit: (at: Found, editor: Editor) => editor.replace(at('Lit', 'line '), [String.raw`two \ `]),
                    promised: [
                        { args: [], input: 'two \\  end\n' },
                        { args: ['after'], input: '' },
                    ],
                },
                { name: 'preserve interleaved redirects across replacement', source: 'rec a <<<in b c', edit: (at: Found, editor: Editor) => editor.replace([at('Word', 'a'), at('Word', 'b')], ['new']), promised: [{ args: ['new', 'c'], input: 'in\n' }] },
                {
                    name: 'assign a value on a command',
                    source: 'ssh h \'rec "$V"\'; rec after',
                    edit: (at: Found, editor: Editor) => editor.assign(at('Stmt', 'ssh h \'rec "$V"\';'), 'V', "x 'y'"),
                    promised: [
                        { args: ["x 'y'"], input: '' },
                        { args: ['after'], input: '' },
                    ],
                },
            ],
            (dialect, row) => ({ dialect, ...row }),
        ),
        ...[
            { name: 'remove flag and value', source: 'rec a -o out b', edit: (at: Found, editor: Editor) => editor.remove([at('Word', '-o'), at('Word', 'out')]), promised: [{ args: ['a', 'b'], input: '' }] },
            { name: 'remove assignment', source: `X=1 ssh h 'rec "$X"'`, edit: (at: Found, editor: Editor) => editor.remove(at('Assign', 'X=1')), promised: [{ args: [''], input: '' }] },
            { name: 'remove redirect', source: 'rec a <<<in', edit: (at: Found, editor: Editor) => editor.remove(at('Redirect', '<<<in')), promised: [{ args: ['a'], input: '' }] },
            { name: 'remove wrapper', source: 'wrap rec y', edit: (at: Found, editor: Editor) => editor.remove(at('Word', 'wrap')), promised: [{ args: ['y'], input: '' }] },
            {
                name: 'remove statement and comment',
                source: 'rec one; rec two # note\nrec three',
                edit: (at: Found, editor: Editor) => editor.remove(at('Stmt', 'rec two')),
                promised: [
                    { args: ['one'], input: '' },
                    { args: ['three'], input: '' },
                ],
            },
            {
                name: 'remove command and heredoc',
                source: 'rec one; rec two <<EOF\nbody\nEOF\nrec three',
                edit: (at: Found, editor: Editor) => editor.remove(at('Stmt', 'rec two <<EOF\nbody\nEOF')),
                promised: [
                    { args: ['one'], input: '' },
                    { args: ['three'], input: '' },
                ],
            },
            {
                name: 'remove command from binary list',
                source: 'rec four && rec five && rec six',
                edit: (at: Found, editor: Editor) => editor.remove(at('Stmt', 'rec five')),
                promised: [
                    { args: ['four'], input: '' },
                    { args: ['six'], input: '' },
                ],
            },
        ].map((row) => ({ dialect: 'bash' as const, ...row })),
    ])(
        '$dialect: $name',
        Effect.fnUntraced(function* ({ dialect, source, edit, promised }) {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const script = yield* shell.read(source, { dialect: named[dialect] });
            const edited = yield* shell.edit(script, (editor) => [edit(finder(script), editor)]);
            const ran = yield* oracle.run(edited.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.pick(['args', 'input'])), promised);
        }),
    );

    suite.effect.each(
        Array.cartesianWith(
            ['bash', 'zsh'] as const,
            [
                { name: 'replace words with Script syntax', source: 'rec old tail', fragment: '"$X" more', edit: (at: Found, editor: Editor, script: Script) => editor.replace(at('Word', 'old'), script), promised: [['value with spaces', 'more', 'tail']] },
                { name: 'replace command with grouped script', source: 'true && rec b', fragment: 'rec x; rec y', edit: (at: Found, editor: Editor, script: Script) => editor.command(at('Stmt', 'rec b'), script), promised: [['x'], ['y']] },
                { name: 'group replacement in a false condition', source: 'false && rec b; rec after', fragment: 'rec x; rec y', edit: (at: Found, editor: Editor, script: Script) => editor.command(at('Stmt', 'rec b'), script), promised: [['after']] },
                { name: 'precede with separator', source: 'false && rec c; rec after', fragment: 'rec p', edit: (at: Found, editor: Editor, script: Script) => editor.precede(script, ';', at('Stmt', 'rec c')), promised: [['after']] },
                { name: 'precede with alternative', source: 'false && rec e; rec after', fragment: 'rec p', edit: (at: Found, editor: Editor, script: Script) => editor.precede(script, '||', at('Stmt', 'rec e')), promised: [['after']] },
                { name: 'follow with conditional', source: 'false\nrec d', fragment: 'rec x; rec y', edit: (at: Found, editor: Editor, script: Script) => editor.follow(at('Stmt', 'false'), '&&', script), promised: [['d']] },
            ],
            (dialect, row) => ({ dialect, ...row }),
        ),
    )(
        '$dialect: $name',
        Effect.fnUntraced(function* ({ dialect, source, fragment, edit, promised }) {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const [script, replacement] = yield* Effect.all([shell.read(source, { dialect: named[dialect] }), shell.read(fragment, { dialect: named[dialect] })]);
            const edited = yield* shell.edit(script, (editor) => [edit(finder(script), editor, replacement)]);
            const ran = yield* oracle.run(edited.argv(), { X: 'value with spaces' });
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), promised);
        }),
    );

    suite.effect.each(
        Array.cartesianWith(
            ['bash', 'zsh'] as const,
            [
                { source: "ssh h 'rec b c'", nested: 'rec b c', word: "'rec b c'", target: 'c', expected: ['b', 'it\'s "quoted"'] },
                { source: 'ssh h "rec d"', nested: 'rec d', word: '"rec d"', target: 'd', expected: ['it\'s "quoted"'] },
            ],
            (dialect, row) => ({ dialect, ...row }),
        ),
    )(
        '$dialect: nested replacement in $word',
        Effect.fnUntraced(function* ({ dialect, source, nested, word, target, expected }) {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const [script, inner] = yield* Effect.all([shell.read(source, { dialect: named[dialect] }), shell.read(nested, { dialect: named.sh })]);
            const edited = yield* shell.edit(script, (editor, within) => [editor.nested(finder(script)('Word', word), within(inner).replace(finder(inner)('Word', target), ['it\'s "quoted"']))]);
            const ran = yield* oracle.run(edited.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [expected]);
        }),
    );

    suite.effect.each([
        { source: 'rec a', edits: (at: Found, editor: Editor) => [editor.replace(at('Word', 'a'), ['b']), editor.replace(at('Word', 'a'), ['c'])], reason: { _tag: 'Edit', offset: 4, kind: 'Overlap' } },
        { source: "rec <<'EOF'\nline\nEOF\n", edits: (at: Found, editor: Editor) => [editor.replace(at('Lit', 'line\nEOF'), ['x\nEOF\n'])], reason: { _tag: 'Edit', offset: 12, kind: 'Delimiter' } },
        { source: 'while rec a; do :; done', edits: (at: Found, editor: Editor) => [editor.remove(at('Stmt', 'rec a;'))], reason: { _tag: 'Edit', offset: 6, kind: 'Position' } },
        { source: 'rec a <<<in b', edits: (at: Found, editor: Editor) => [editor.remove([at('Word', 'a'), at('Word', 'b')])], reason: { _tag: 'Edit', offset: 4, kind: 'Position' } },
        { source: 'rec a', edits: (at: Found, editor: Editor) => [editor.assign(at('Stmt', 'rec a'), 'bad name', 'v')], reason: { _tag: 'Edit', offset: 0, kind: 'Value' } },
        { source: 'if true; then rec a; fi', edits: (at: Found, editor: Editor) => [editor.assign(at('Stmt', 'if true; then rec a; fi'), 'X', 'v')], reason: { _tag: 'Edit', offset: 0, kind: 'Position' } },
    ] as const)(
        'refuses $reason.kind at $reason.offset in $source',
        Effect.fnUntraced(function* ({ source, edits, reason }) {
            const [shell, { named }] = yield* Effect.all([Shell, Dialects]);
            const script = yield* shell.read(source, { dialect: named.bash });
            const error = yield* Effect.flip(shell.edit(script, (editor) => edits(finder(script), editor)));
            assert.deepStrictEqual(error.reason, reason);
        }),
    );

    suite.effect(
        'replaces a sole required statement with a successful no-op',
        Effect.fnUntraced(function* () {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const script = yield* shell.read('if true; then rec old; fi; rec next', { dialect: named.bash });
            const edited = yield* shell.edit(script, (editor) => [editor.remove(finder(script)('Stmt', 'rec old;'))]);
            const ran = yield* oracle.run(edited.argv());
            assert.strictEqual(edited.source, 'if true; then :; fi; rec next');
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['next']]);
        }),
    );

    suite.effect(
        'requotes a new head word instead of treating it as an assignment',
        Effect.fnUntraced(function* () {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const script = yield* shell.read('wrap x=1', { dialect: named.bash });
            const edited = yield* shell.edit(script, (editor) => [editor.remove(finder(script)('Word', 'wrap'))]);
            assert.deepStrictEqual(edited.tree.nodes('Assign'), []);
            assert.deepStrictEqual(
                edited.tree.nodes('Word').map((word) => edited.text(word)),
                [Option.some('x=1')],
            );
            assert.strictEqual((yield* oracle.run(edited.argv())).exit, 127);
        }),
    );

    suite.effect(
        'refuses an edit introducing a newline before a pending heredoc body',
        Effect.fnUntraced(function* () {
            const [shell, { named }] = yield* Effect.all([Shell, Dialects]);
            const [script, replacement] = yield* Effect.all([shell.read('rec <<EOF; rec old\nbody\nEOF\n', { dialect: named.bash }), shell.read('rec x\nrec y', { dialect: named.bash })]);
            const error = yield* Effect.flip(shell.edit(script, (editor) => [editor.command(finder(script)('Stmt', 'rec old'), replacement)]));
            assert.deepStrictEqual(error.reason, { _tag: 'Edit', offset: 11, kind: 'Position' });
        }),
    );

    suite.effect(
        'preserves tab stripping and redaction in a nested heredoc edit',
        Effect.fnUntraced(function* () {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const [script, inner] = yield* Effect.all([shell.read("rec <<-'EOF'\n\trec old\n\tEOF\n", { dialect: named.bash }), shell.read('rec old\n', { dialect: named.bash })]);
            const outer = finder(script)('Word', '\trec old\n\tEOF');
            const edited = yield* shell.edit(script, (editor, within) => [editor.nested(outer, within(inner).replace(finder(inner)('Word', 'old'), [Redacted.make('sample', { label: 'example' })]))]);
            const ran = yield* oracle.run(edited.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.pick(['args', 'input'])), [{ args: [], input: 'rec sample\n' }]);
            assert.strictEqual(edited.toString(), "rec <<-'EOF'\n\trec <redacted:example>\n\tEOF\n");
        }),
    );

    suite.effect(
        'applies identical insertions once',
        Effect.fnUntraced(function* () {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const script = yield* shell.read('rec old', { dialect: named.bash });
            const target = finder(script)('Word', 'old');
            const edited = yield* shell.edit(script, (editor) => [editor.after(target, ['new']), editor.after(target, ['new'])]);
            const ran = yield* oracle.run(edited.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['old', 'new']]);
        }),
    );

    suite.effect(
        'inherits redaction when replacing a redacted argument with another value',
        Effect.fnUntraced(function* () {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const script = yield* shell.script(named.bash)`rec ${Redacted.make('old', { label: 'example' })} visible`;
            const edited = yield* shell.edit(script, (editor) => [editor.replace(finder(script)('Word', 'old'), ['new'])]);
            const ran = yield* oracle.run(edited.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['new', 'visible']]);
            assert.strictEqual(edited.toString(), 'rec <redacted:example> visible');
            assert.isTrue(Redacted.isRedacted(edited.argv()[2]));
        }),
    );
});
