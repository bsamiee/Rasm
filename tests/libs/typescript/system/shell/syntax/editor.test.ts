import { assert, layer } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Shell } from '@rasm/shell/shell';
import type { Editor } from '@rasm/shell/syntax/editor';
import type { Script } from '@rasm/shell/syntax/script';
import { Array, Effect, Layer, Option, Redacted, Struct } from 'effect';
import type { Node } from 'sh-syntax';
import { InstalledDialects } from '#/installed-dialects';
import { RealShell } from '#/real-shell';

// --- [TYPES] ---------------------------------------------------------------------------

type NodeFinder = <T extends Node['type']>(type: T, written: string) => Extract<Node, { readonly type: T }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const findNode =
    (script: Script): NodeFinder =>
    (type, written) =>
        Option.getOrThrow(Array.findFirst(script.tree.nodes(type), (node) => script.source.slice(script.tree.located(node.start), script.tree.located(node.end)) === written));

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effectContext(InstalledDialects.open), { excludeTestServices: true })('editor', (it) => {
    it.effect.each([
        ...Array.cartesianWith(
            ['bash', 'zsh'] as const,
            [
                {
                    name: 'replace adjacent words',
                    source: 'rec a -o out b; rec c',
                    edit: (at: NodeFinder, editor: Editor) => editor.replace([at('Word', '-o'), at('Word', 'out')], ['--x', "it's two words"]),
                    expected: [
                        { args: ['a', '--x', "it's two words", 'b'], input: '' },
                        { args: ['c'], input: '' },
                    ],
                },
                { name: 'insert after a word', source: 'rec a b', edit: (at: NodeFinder, editor: Editor) => editor.after(at('Word', 'a'), ['{a,b}']), expected: [{ args: ['a', '{a,b}', 'b'], input: '' }] },
                { name: 'insert before program', source: 'rec a', edit: (at: NodeFinder, editor: Editor) => editor.before(at('Word', 'rec'), ['rec', 'pre']), expected: [{ args: ['pre', 'rec', 'a'], input: '' }] },
                { name: 'replace inside double quotes', source: 'rec "pre $x post"', edit: (at: NodeFinder, editor: Editor) => editor.replace(at('ParamExp', '$x'), ['a"$b\\']), expected: [{ args: [String.raw`pre a"$b\ post`], input: '' }] },
                {
                    name: 'replace inside a heredoc body',
                    source: 'rec <<EOF\nline $x end\nEOF\nrec after',
                    edit: (at: NodeFinder, editor: Editor) => editor.replace(at('Lit', 'line '), [String.raw`two \ `]),
                    expected: [
                        { args: [], input: 'two \\  end\n' },
                        { args: ['after'], input: '' },
                    ],
                },
                { name: 'preserve interleaved redirect across replacement', source: 'rec a <<<in b c', edit: (at: NodeFinder, editor: Editor) => editor.replace([at('Word', 'a'), at('Word', 'b')], ['new']), expected: [{ args: ['new', 'c'], input: 'in\n' }] },
                {
                    name: 'assign a value on a command',
                    source: 'ssh h \'rec "$V"\'; rec after',
                    edit: (at: NodeFinder, editor: Editor) => editor.assign(at('Stmt', 'ssh h \'rec "$V"\';'), 'V', "x 'y'"),
                    expected: [
                        { args: ["x 'y'"], input: '' },
                        { args: ['after'], input: '' },
                    ],
                },
            ],
            (dialect, row) => ({ dialect, ...row }),
        ),
        ...[
            { name: 'remove flag and value', source: 'rec a -o out b', edit: (at: NodeFinder, editor: Editor) => editor.remove([at('Word', '-o'), at('Word', 'out')]), expected: [{ args: ['a', 'b'], input: '' }] },
            { name: 'remove assignment', source: `X=1 ssh h 'rec "$X"'`, edit: (at: NodeFinder, editor: Editor) => editor.remove(at('Assign', 'X=1')), expected: [{ args: [''], input: '' }] },
            { name: 'remove redirect', source: 'rec a <<<in', edit: (at: NodeFinder, editor: Editor) => editor.remove(at('Redirect', '<<<in')), expected: [{ args: ['a'], input: '' }] },
            { name: 'remove wrapper', source: 'wrap rec y', edit: (at: NodeFinder, editor: Editor) => editor.remove(at('Word', 'wrap')), expected: [{ args: ['y'], input: '' }] },
            {
                name: 'remove statement and trailing comment',
                source: 'rec one; rec two # note\nrec three',
                edit: (at: NodeFinder, editor: Editor) => editor.remove(at('Stmt', 'rec two')),
                expected: [
                    { args: ['one'], input: '' },
                    { args: ['three'], input: '' },
                ],
            },
            {
                name: 'remove command and heredoc body',
                source: 'rec one; rec two <<EOF\nbody\nEOF\nrec three',
                edit: (at: NodeFinder, editor: Editor) => editor.remove(at('Stmt', 'rec two <<EOF\nbody\nEOF')),
                expected: [
                    { args: ['one'], input: '' },
                    { args: ['three'], input: '' },
                ],
            },
            {
                name: 'remove command from binary list',
                source: 'rec four && rec five && rec six',
                edit: (at: NodeFinder, editor: Editor) => editor.remove(at('Stmt', 'rec five')),
                expected: [
                    { args: ['four'], input: '' },
                    { args: ['six'], input: '' },
                ],
            },
        ].map((row) => ({ dialect: 'bash' as const, ...row })),
    ])(
        '$dialect applies $name matching the real shell',
        Effect.fnUntraced(function* ({ dialect, source, edit, expected }) {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const script = yield* shell.read(source, { dialect: named[dialect] });
            const edited = yield* shell.edit(script, (editor) => [edit(findNode(script), editor)]);
            const ran = yield* realShell.run(edited.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.pick(['args', 'input'])), expected);
        }),
    );

    it.effect.each(
        Array.cartesianWith(
            ['bash', 'zsh'] as const,
            [
                { name: 'replace word with Script syntax', source: 'rec old tail', fragment: '"$X" more', edit: (at: NodeFinder, editor: Editor, script: Script) => editor.replace(at('Word', 'old'), script), expected: [['value with spaces', 'more', 'tail']] },
                { name: 'replace command with grouped script', source: 'true && rec b', fragment: 'rec x; rec y', edit: (at: NodeFinder, editor: Editor, script: Script) => editor.command(at('Stmt', 'rec b'), script), expected: [['x'], ['y']] },
                { name: 'group replacement in a false condition', source: 'false && rec b; rec after', fragment: 'rec x; rec y', edit: (at: NodeFinder, editor: Editor, script: Script) => editor.command(at('Stmt', 'rec b'), script), expected: [['after']] },
                { name: 'precede with separator inside false condition', source: 'false && rec c; rec after', fragment: 'rec p', edit: (at: NodeFinder, editor: Editor, script: Script) => editor.precede(script, ';', at('Stmt', 'rec c')), expected: [['after']] },
                { name: 'precede with alternative inside false condition', source: 'false && rec e; rec after', fragment: 'rec p', edit: (at: NodeFinder, editor: Editor, script: Script) => editor.precede(script, '||', at('Stmt', 'rec e')), expected: [['after']] },
                { name: 'follow with grouped conditional', source: 'false\nrec d', fragment: 'rec x; rec y', edit: (at: NodeFinder, editor: Editor, script: Script) => editor.follow(at('Stmt', 'false'), '&&', script), expected: [['d']] },
            ],
            (dialect, row) => ({ dialect, ...row }),
        ),
    )(
        '$dialect applies $name preserving shell precedence',
        Effect.fnUntraced(function* ({ dialect, source, fragment, edit, expected }) {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const [script, replacement] = yield* Effect.all([shell.read(source, { dialect: named[dialect] }), shell.read(fragment, { dialect: named[dialect] })]);
            const edited = yield* shell.edit(script, (editor) => [edit(findNode(script), editor, replacement)]);
            const ran = yield* realShell.run(edited.argv(), { X: 'value with spaces' });
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), expected);
        }),
    );

    it.effect.each(
        Array.cartesianWith(
            ['bash', 'zsh'] as const,
            [
                { source: "ssh h 'rec b c'", nested: 'rec b c', word: "'rec b c'", target: 'c', expected: ['b', 'it\'s "quoted"'] },
                { source: 'ssh h "rec d"', nested: 'rec d', word: '"rec d"', target: 'd', expected: ['it\'s "quoted"'] },
            ],
            (dialect, row) => ({ dialect, ...row }),
        ),
    )(
        '$dialect re-quotes nested replacement inside $word',
        Effect.fnUntraced(function* ({ dialect, source, nested, word, target, expected }) {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const [script, inner] = yield* Effect.all([shell.read(source, { dialect: named[dialect] }), shell.read(nested, { dialect: named.sh })]);
            const edited = yield* shell.edit(script, (editor, within) => [editor.nested(findNode(script)('Word', word), within(inner).replace(findNode(inner)('Word', target), ['it\'s "quoted"']))]);
            const ran = yield* realShell.run(edited.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [expected]);
        }),
    );

    it.effect.each([
        { name: 'overlapping edits on one word', source: 'rec a', edits: (at: NodeFinder, editor: Editor) => [editor.replace(at('Word', 'a'), ['b']), editor.replace(at('Word', 'a'), ['c'])], reason: { _tag: 'Edit', offset: 4, kind: 'Overlap' } },
        { name: 'heredoc replacement introducing delimiter', source: "rec <<'EOF'\nline\nEOF\n", edits: (at: NodeFinder, editor: Editor) => [editor.replace(at('Lit', 'line\nEOF'), ['x\nEOF\n'])], reason: { _tag: 'Edit', offset: 12, kind: 'Delimiter' } },
        { name: 'removing sole loop condition', source: 'while rec a; do :; done', edits: (at: NodeFinder, editor: Editor) => [editor.remove(at('Stmt', 'rec a;'))], reason: { _tag: 'Edit', offset: 6, kind: 'Position' } },
        { name: 'removing non-contiguous words across redirect', source: 'rec a <<<in b', edits: (at: NodeFinder, editor: Editor) => [editor.remove([at('Word', 'a'), at('Word', 'b')])], reason: { _tag: 'Edit', offset: 4, kind: 'Position' } },
        { name: 'assigning an invalid variable name', source: 'rec a', edits: (at: NodeFinder, editor: Editor) => [editor.assign(at('Stmt', 'rec a'), 'bad name', 'v')], reason: { _tag: 'Edit', offset: 0, kind: 'Value' } },
        { name: 'assigning on a compound command', source: 'if true; then rec a; fi', edits: (at: NodeFinder, editor: Editor) => [editor.assign(at('Stmt', 'if true; then rec a; fi'), 'X', 'v')], reason: { _tag: 'Edit', offset: 0, kind: 'Position' } },
    ] as const)(
        'refuses $name as $reason.kind at offset $reason.offset',
        Effect.fnUntraced(function* ({ source, edits, reason }) {
            const [shell, { named }] = yield* Effect.all([Shell, InstalledDialects]);
            const script = yield* shell.read(source, { dialect: named.bash });
            const error = yield* Effect.flip(shell.edit(script, (editor) => edits(findNode(script), editor)));
            assert.deepStrictEqual(error.reason, reason);
        }),
    );

    it.effect(
        'refuses an edit introducing a newline before a pending heredoc body',
        Effect.fnUntraced(function* () {
            const [shell, { named }] = yield* Effect.all([Shell, InstalledDialects]);
            const [script, replacement] = yield* Effect.all([shell.read('rec <<EOF; rec old\nbody\nEOF\n', { dialect: named.bash }), shell.read('rec x\nrec y', { dialect: named.bash })]);
            const error = yield* Effect.flip(shell.edit(script, (editor) => [editor.command(findNode(script)('Stmt', 'rec old'), replacement)]));
            assert.deepStrictEqual(error.reason, { _tag: 'Edit', offset: 11, kind: 'Position' });
        }),
    );

    it.effect(
        'replaces a sole required statement with a successful no-op',
        Effect.fnUntraced(function* () {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const script = yield* shell.read('if true; then rec old; fi; rec next', { dialect: named.bash });
            const edited = yield* shell.edit(script, (editor) => [editor.remove(findNode(script)('Stmt', 'rec old;'))]);
            const ran = yield* realShell.run(edited.argv());
            assert.strictEqual(edited.source, 'if true; then :; fi; rec next');
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['next']]);
        }),
    );

    it.effect(
        'requotes a promoted head word so the shell runs it as a command instead of an assignment',
        Effect.fnUntraced(function* () {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const script = yield* shell.read('wrap x=1', { dialect: named.bash });
            const edited = yield* shell.edit(script, (editor) => [editor.remove(findNode(script)('Word', 'wrap'))]);
            assert.deepStrictEqual(edited.tree.nodes('Assign'), []);
            assert.deepStrictEqual(
                edited.tree.nodes('Word').map((word) => edited.text(word)),
                [Option.some('x=1')],
            );
            assert.strictEqual((yield* realShell.run(edited.argv())).exit, 127);
        }),
    );

    it.effect(
        'preserves tab stripping and redaction in a nested heredoc edit',
        Effect.fnUntraced(function* () {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const [script, inner] = yield* Effect.all([shell.read("rec <<-'EOF'\n\trec old\n\tEOF\n", { dialect: named.bash }), shell.read('rec old\n', { dialect: named.bash })]);
            const outer = findNode(script)('Word', '\trec old\n\tEOF');
            const edited = yield* shell.edit(script, (editor, within) => [editor.nested(outer, within(inner).replace(findNode(inner)('Word', 'old'), [Redacted.make('sample', { label: 'example' })]))]);
            const ran = yield* realShell.run(edited.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.pick(['args', 'input'])), [{ args: [], input: 'rec sample\n' }]);
            assert.strictEqual(edited.toString(), "rec <<-'EOF'\n\trec <redacted:example>\n\tEOF\n");
        }),
    );

    it.effect(
        'deduplicates identical insertions and applies reverse-ordered disjoint edits cleanly',
        Effect.fnUntraced(function* () {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const script = yield* shell.read('rec first second', { dialect: named.bash });
            const at = findNode(script);
            const first = at('Word', 'first');
            const second = at('Word', 'second');
            const edited = yield* shell.edit(script, (editor) => [editor.replace(second, ['two']), editor.after(first, ['mid']), editor.after(first, ['mid'])]);
            const ran = yield* realShell.run(edited.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['first', 'mid', 'two']]);
        }),
    );

    it.effect(
        'inherits redaction when replacing a redacted argument with plain text',
        Effect.fnUntraced(function* () {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const script = yield* shell.script(named.bash)`rec ${Redacted.make('old', { label: 'example' })} visible`;
            const edited = yield* shell.edit(script, (editor) => [editor.replace(findNode(script)('Word', 'old'), ['new'])]);
            const ran = yield* realShell.run(edited.argv());
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['new', 'visible']]);
            assert.strictEqual(edited.toString(), 'rec <redacted:example> visible');
            assertTrue(Redacted.isRedacted(edited.argv()[2]));
        }),
    );
});
