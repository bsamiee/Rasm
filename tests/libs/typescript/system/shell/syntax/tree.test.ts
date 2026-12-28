import { assert, describe, it } from '@effect/vitest';
import { Tree } from '@rasm/shell/syntax/tree';
import { Array, Option } from 'effect';
import { LangVariant } from 'sh-syntax';
import { processor } from 'sh-syntax/sync';

// --- [FIXTURES] ------------------------------------------------------------------------

const index = (source: string) => Tree.index(source, processor(source, { variant: LangVariant.LangBash }));

// --- [TESTS] ---------------------------------------------------------------------------

describe('syntax tree', () => {
    // --- [WORDS]

    it('shares immutable parameter reads across consumers of a command', () => {
        const tree = index('rec "$ink" "$paper"');
        const command = Array.getUnsafe(tree.nodes('CallExpr'), 0);
        const names = tree.reads(command);
        assert.strictEqual(Object.isFrozen(names), true);
        assert.strictEqual(tree.reads(command), names);
        assert.deepStrictEqual(names, ['ink', 'paper']);
    });

    it.each([
        {
            source: 'color=é printf blue > sheet <<< input',
            words: [
                ['é', 'Assignment'],
                ['printf', 'Argument'],
                ['blue', 'Argument'],
                ['sheet', 'Redirect'],
                ['input', 'Operand'],
            ],
        },
        {
            source: 'case 𝄞 in 𝄞*) :;; esac',
            words: [
                ['𝄞', 'Operand'],
                ['𝄞*', 'Pattern'],
                [':', 'Argument'],
            ],
        },
        {
            source: '[[ é == é* && 𝄞 =~ ^𝄞. ]]',
            words: [
                ['é', 'Operand'],
                ['é*', 'Pattern'],
                ['𝄞', 'Operand'],
                ['^𝄞.', 'Regex'],
            ],
        },
    ])('finds the original text and syntactic role of each word in $source', ({ source, words }) => {
        const tree = index(source);
        const ordered = tree.nodes('Word').toSorted((left, right) => tree.start(left) - tree.start(right));
        assert.deepStrictEqual(
            ordered.map((node) => [source.slice(tree.start(node), tree.end(node)), tree.role(node)]),
            words,
        );
    });

    it.each([
        { delimiter: "'EOF'", redirect: '<<', role: 'VerbatimHeredoc', expands: false, strips: false },
        { delimiter: String.raw`\EOF`, redirect: '<<', role: 'VerbatimHeredoc', expands: false, strips: false },
        { delimiter: 'EOF', redirect: '<<', role: 'Heredoc', expands: true, strips: false },
        { delimiter: 'EOF', redirect: '<<-', role: 'Heredoc', expands: true, strips: true },
    ])('classifies heredoc body of $redirect$delimiter as $role with expands=$expands and strips=$strips', ({ delimiter, redirect, role, expands, strips }) => {
        const tree = index(`cat ${redirect}${delimiter}\n\tink\nEOF\n`);
        const redirection = Array.getUnsafe(tree.heredocs, 0);
        const body = Option.getOrThrow(Option.fromNullishOr(redirection.hdoc));
        assert.strictEqual(tree.role(body), role);
        assert.deepStrictEqual(tree.heredoc(body), Option.some({ redirect: redirection, expands, strips }));
    });

    // --- [STATEMENTS]

    it('returns sibling statements within their own list and none inside a binary command', () => {
        const source = 'echo 𝄞; { echo red; echo blue; }; echo a && echo b';
        const tree = index(source);
        const body = (node: (typeof tree.syntax.stmts)[number]) => source.slice(tree.start(node), tree.bodyEnd(node));
        const statements = new Map(tree.nodes('Stmt').map((node) => [body(node), node]));
        assert.deepStrictEqual(
            ['echo blue', 'echo 𝄞', 'echo a', 'echo b'].map((text) => Option.map(tree.siblings(Option.getOrThrow(Option.fromUndefinedOr(statements.get(text)))), Array.map(body))),
            [Option.some(['echo red', 'echo blue']), Option.some(['echo 𝄞', '{ echo red; echo blue; }', 'echo a && echo b']), Option.none(), Option.none()],
        );
    });

    it.each([
        { source: 'echo ink; # comment\necho paper\n', body: 'echo ink', visible: 'echo ink;' },
        { source: 'cat <<EOF\nink\nEOF\necho paper\n', body: 'cat <<EOF', visible: 'cat <<EOF' },
        { source: 'echo "𝄞" > page; echo paper', body: 'echo "𝄞" > page', visible: 'echo "𝄞" > page;' },
    ])('ends statement body before terminator, comment, or deferred heredoc in $source', ({ source, body, visible }) => {
        const tree = index(source);
        const statement = Array.getUnsafe(tree.syntax.stmts, 0);
        const text = (end: number) => source.slice(tree.start(statement), end);
        assert.deepStrictEqual([text(tree.bodyEnd(statement)), text(tree.visibleEnd(statement))], [body, visible]);
    });
});
