import { assert, describe, it } from '@effect/vitest';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Tree } from '@rasm/shell/syntax/tree';
import { Array, Effect, Option } from 'effect';
import { LangVariant } from 'sh-syntax';
import { processor } from 'sh-syntax/sync';
import { Dialects } from '#/dialects';

// --- [OPERATIONS] ----------------------------------------------------------------------

const index = (source: string) => Tree.index(source, processor(source, { variant: LangVariant.LangBash }));
const field = Effect.fnUntraced(function* (word: string) {
    const shell = yield* Shell;
    const script = yield* shell.read(`printf %s ${word}`, { dialect: Dialect.posix('sh', {}) });
    const node = Option.getOrThrow(Array.last(script.tree.nodes('Word')));
    const { expansion } = script.expand(node);
    const expanded = Option.getOrThrow(Option.liftPredicate(expansion, (held) => held._tag === 'Expanded'));
    return yield* Effect.fromOption(Array.head(expanded.fields));
});
const known = (value: string) => field(`'${value}'`);
const symbolic = (prefix: string, suffix: string) => field(`"${prefix}$$${suffix}"`);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Dialects.layer)('field transformations', (suite) => {
    suite.effect.each([
        { directory: '/work/art', value: '../ink/./red', expected: '/work/ink/red' },
        { directory: '/work/art', value: '/paper//./white', expected: '/paper/white' },
        { directory: '/', value: '../../paper', expected: '/paper' },
        { directory: '/work', value: '.', expected: '/work' },
        { directory: '/work', value: '', expected: '' },
    ])(
        'resolves $value from $directory without crossing the root',
        Effect.fnUntraced(function* ({ directory, value, expected }) {
            const [base, path] = yield* Effect.all([known(directory), known(value)]);
            assert.deepStrictEqual(path.resolve(base).text, Option.some(expected));
        }),
    );

    suite.effect(
        'normalizes a known directory prefix while retaining unknown segments and suffix',
        Effect.fnUntraced(function* () {
            const [base, relative] = yield* Effect.all([known('/work/art'), symbolic('../ink/', '.png')]);
            const resolved = relative.resolve(base);
            assert.deepStrictEqual([resolved.prefix, resolved.suffix, resolved.text], ['/work/ink/', '.png', Option.none()]);
            assert.deepStrictEqual(
                resolved.pieces.filter(({ _tag }) => _tag === 'Unknown'),
                relative.pieces.filter(({ _tag }) => _tag === 'Unknown'),
            );
        }),
    );

    suite.effect(
        'does not assume an unknown-leading path is relative to its working directory',
        Effect.fnUntraced(function* () {
            const [base, unknown] = yield* Effect.all([known('/work'), symbolic('', '.png')]);
            assert.deepStrictEqual(unknown.text, Option.none());
            assert.deepStrictEqual(unknown.resolve(base), unknown);
        }),
    );

    suite.effect.each([
        { count: 0, expected: 'ink' },
        { count: 1, expected: 'nk' },
        { count: 3, expected: '' },
        { count: 5, expected: '' },
    ])(
        'drops $count code units from a known word',
        Effect.fnUntraced(function* ({ count, expected }) {
            const word = yield* known('ink');
            assert.deepStrictEqual(word.drop(count).text, Option.some(expected));
        }),
    );

    suite.effect(
        'drops a flag prefix across adjacent text pieces without consuming unknown data',
        Effect.fnUntraced(function* () {
            const written = yield* field(`'--'output="pre$$.png"`);
            const trimmed = written.drop('--output='.length);
            assert.deepStrictEqual([trimmed.prefix, trimmed.suffix, trimmed.text], ['pre', '.png', Option.none()]);
            assert.deepStrictEqual(
                trimmed.pieces.filter(({ _tag }) => _tag === 'Unknown'),
                written.pieces.filter(({ _tag }) => _tag === 'Unknown'),
            );
        }),
    );

    suite.effect.each([
        { directory: '/work', value: 'ink', expected: '/work/ink' },
        { directory: '/work', value: '/', expected: '/' },
        { directory: '/work', value: 'a[1]', expected: '/work/a[1]' },
    ])(
        'identifies the root of a recursive subtree for $value',
        Effect.fnUntraced(function* ({ directory, value, expected }) {
            const [base, path, literal] = yield* Effect.all([known(directory), known(value), known(`${expected}/**`)]);
            const resolved = path.resolve(base);
            const subtree = Option.getOrThrow(resolved.subtree);
            assert.deepStrictEqual(subtree.treeRoot, Option.some(expected));
            assert.deepStrictEqual(resolved.treeRoot, Option.none());
            assert.deepStrictEqual(literal.treeRoot, Option.none());
        }),
    );

    suite.effect(
        'keeps the subtree matching the normalized directory rather than a sibling',
        Effect.fnUntraced(function* () {
            const [base, path] = yield* Effect.all([known('/work/art'), known('ink')]);
            const subtree = Option.getOrThrow(path.subtree).resolve(base);
            assert.deepStrictEqual(subtree.treeRoot, Option.some('/work/art/ink'));
            assert.deepStrictEqual(subtree.matches('/work/art/ink/red/page.png'), Option.some(true));
            assert.deepStrictEqual(subtree.matches('/work/art/paper/page.png'), Option.some(false));
        }),
    );
});

describe('syntax tree structure', () => {
    it.each([
        { source: 'color=blue', word: 'blue', role: 'Assignment' },
        { source: 'printf blue', word: 'blue', role: 'Argument' },
        { source: 'printf blue > sheet', word: 'sheet', role: 'Redirect' },
        { source: 'case blue in blue*) :;; esac', word: 'blue*', role: 'Pattern' },
        { source: 'case blue in red) :;; esac', word: 'blue', role: 'Operand' },
        { source: '[[ blue == b* ]]', word: 'b*', role: 'Pattern' },
        { source: '[[ blue == b* ]]', word: 'blue', role: 'Operand' },
        { source: 'cat <<EOF\nink\nEOF\n', word: 'EOF', role: 'Operand' },
    ])('classifies $word in $source as $role', ({ source, word, role }) => {
        const tree = index(source);
        const found = Option.getOrThrow(Array.findFirst(tree.nodes('Word'), (node) => source.slice(tree.start(node), tree.end(node)) === word));
        assert.strictEqual(tree.role(found), role);
    });

    it.each([
        { delimiter: 'EOF', redirect: '<<', role: 'Heredoc', expands: true, strips: false },
        { delimiter: "'EOF'", redirect: '<<', role: 'VerbatimHeredoc', expands: false, strips: false },
        { delimiter: 'EOF', redirect: '<<-', role: 'Heredoc', expands: true, strips: true },
    ])('classifies body of $redirect$delimiter independently of its delimiter', ({ delimiter, redirect, role, expands, strips }) => {
        const tree = index(`cat ${redirect}${delimiter}\n\tink\nEOF\n`);
        const redirection = Option.getOrThrow(Array.head(tree.heredocs));
        const body = Option.getOrThrow(Option.fromNullishOr(redirection.hdoc));
        assert.strictEqual(tree.role(body), role);
        assert.deepStrictEqual(tree.heredoc(body), Option.some({ redirect: redirection, expands, strips }));
    });

    it('returns sibling statements from their own block without crossing its boundary', () => {
        const source = 'echo before; { echo red; echo blue; }; echo after';
        const tree = index(source);
        const first = Option.getOrThrow(Array.head(tree.syntax.stmts));
        const red = Option.getOrThrow(Array.findFirst(tree.nodes('Stmt'), (node) => source.slice(tree.start(node), tree.body(node)) === 'echo red'));
        const blue = Option.getOrThrow(Array.findFirst(tree.nodes('Stmt'), (node) => source.slice(tree.start(node), tree.body(node)) === 'echo blue'));
        assert.deepStrictEqual(tree.siblings(red), Option.some([red, blue]));
        assert.deepStrictEqual(tree.siblings(first), Option.some(tree.syntax.stmts));
    });

    it('returns ordered ancestor links from the root to a nested word', () => {
        const source = '{ echo blue; }';
        const tree = index(source);
        const word = Option.getOrThrow(Array.findFirst(tree.nodes('Word'), (node) => source.slice(tree.start(node), tree.end(node)) === 'blue'));
        assert.deepStrictEqual(
            tree.path(word).map(({ node, prop, index: position }) => [node.type, prop, position]),
            [
                ['File', null, null],
                ['Stmt', 'stmts', 0],
                ['Block', 'cmd', null],
                ['Stmt', 'stmts', 0],
                ['CallExpr', 'cmd', null],
                ['Word', 'args', 1],
            ],
        );
    });

    it.each([
        { source: 'echo ink; # comment\necho paper\n', body: 'echo ink', visible: 'echo ink;' },
        { source: 'cat <<EOF\nink\nEOF\necho paper\n', body: 'cat <<EOF', visible: 'cat <<EOF' },
        { source: 'echo "é" > page; echo paper', body: 'echo "é" > page', visible: 'echo "é" > page;' },
    ])('ends statement body before terminator, comment or deferred heredoc in $source', ({ source, body, visible }) => {
        const tree = index(source);
        const statement = Option.getOrThrow(Array.head(tree.syntax.stmts));
        assert.strictEqual(source.slice(tree.start(statement), tree.body(statement)), body);
        assert.strictEqual(source.slice(tree.start(statement), tree.visible(statement)), visible);
    });
});
