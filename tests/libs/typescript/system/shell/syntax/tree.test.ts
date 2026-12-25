import { assert, describe, it } from '@effect/vitest';
import { Tree } from '@rasm/shell/syntax/tree';
import { Array, Option } from 'effect';
import { LangVariant } from 'sh-syntax';
import { processor } from 'sh-syntax/sync';

// --- [FIXTURES] ------------------------------------------------------------------------

const index = (source: string) => Tree.index(source, processor(source, { variant: LangVariant.LangBash }));

// --- [TESTS] ---------------------------------------------------------------------------

describe('syntax tree', () => {
    it.each([
        { source: 'color=blue', word: 'blue', role: 'Assignment' },
        { source: 'printf blue', word: 'blue', role: 'Argument' },
        { source: 'printf blue > sheet', word: 'sheet', role: 'Redirect' },
        { source: 'printf <<< blue', word: 'blue', role: 'Operand' },
        { source: 'case blue in blue*) :;; esac', word: 'blue*', role: 'Pattern' },
        { source: 'case blue in red) :;; esac', word: 'blue', role: 'Operand' },
        { source: '[[ blue == b* ]]', word: 'blue', role: 'Operand' },
        { source: '[[ blue == b* ]]', word: 'b*', role: 'Pattern' },
    ])('classifies $word in $source as $role', ({ source, word, role }) => {
        const tree = index(source);
        const target = Option.getOrThrow(Array.findFirst(tree.nodes('Word'), (node) => source.slice(tree.start(node), tree.end(node)) === word));
        assert.strictEqual(tree.role(target), role);
    });

    it.each([
        { delimiter: "'EOF'", redirect: '<<', role: 'VerbatimHeredoc', expands: false, strips: false },
        { delimiter: String.raw`\EOF`, redirect: '<<', role: 'VerbatimHeredoc', expands: false, strips: false },
        { delimiter: 'EOF', redirect: '<<', role: 'Heredoc', expands: true, strips: false },
        { delimiter: 'EOF', redirect: '<<-', role: 'Heredoc', expands: true, strips: true },
    ])('classifies heredoc body of $redirect$delimiter as $role with expands=$expands and strips=$strips', ({ delimiter, redirect, role, expands, strips }) => {
        const tree = index(`cat ${redirect}${delimiter}\n\tink\nEOF\n`);
        const redirection = Option.getOrThrow(Array.head(tree.heredocs));
        const body = Option.getOrThrow(Option.fromNullishOr(redirection.hdoc));
        assert.strictEqual(tree.role(body), role);
        assert.deepStrictEqual(tree.heredoc(body), Option.some({ redirect: redirection, expands, strips }));
    });

    it('returns sibling statements within their own list and none inside a binary command', () => {
        const source = 'echo before; { echo red; echo blue; }; echo a && echo b';
        const tree = index(source);
        const body = (node: (typeof tree.syntax.stmts)[number]) => source.slice(tree.start(node), tree.bodyEnd(node));
        const statements = new Map(tree.nodes('Stmt').map((node) => [body(node), node]));
        assert.deepStrictEqual(
            ['echo red', 'echo blue', 'echo before', 'echo a', 'echo b'].map((text) => Option.map(tree.siblings(Option.getOrThrow(Option.fromUndefinedOr(statements.get(text)))), Array.map(body))),
            [Option.some(['echo red', 'echo blue']), Option.some(['echo red', 'echo blue']), Option.some(['echo before', '{ echo red; echo blue; }', 'echo a && echo b']), Option.none(), Option.none()],
        );
    });

    it.each([
        { source: 'echo ink; # comment\necho paper\n', body: 'echo ink', visible: 'echo ink;' },
        { source: 'cat <<EOF\nink\nEOF\necho paper\n', body: 'cat <<EOF', visible: 'cat <<EOF' },
        { source: 'echo "é" > page; echo paper', body: 'echo "é" > page', visible: 'echo "é" > page;' },
    ])('ends statement body before terminator, comment, or deferred heredoc in $source', ({ source, body, visible }) => {
        const tree = index(source);
        const statement = Option.getOrThrow(Array.head(tree.syntax.stmts));
        assert.strictEqual(source.slice(tree.start(statement), tree.bodyEnd(statement)), body);
        assert.strictEqual(source.slice(tree.start(statement), tree.visibleEnd(statement)), visible);
    });
});
