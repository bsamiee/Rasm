import { posix } from 'node:path';
import { assert, layer } from '@effect/vitest';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Arbitrary, Array, Effect, FileSystem, Layer, Option, Schema } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { processor } from 'sh-syntax/sync';

// --- [CONSTANTS] -----------------------------------------------------------------------

const segment = Schema.Literals(['a', 'b', 'dir', '.', '..', 'a[1]', 'space name']);
const absoluteDirectory = Arbitrary.map(Arbitrary.array(Arbitrary.schema(segment), { maxLength: 4 }), (segments) => `/${segments.join('/')}`);
const nonEmptyPath = Arbitrary.map(
    Arbitrary.all({ leading: Arbitrary.schema(Schema.Literals(['', '/', '//'])), segments: Arbitrary.array(Arbitrary.schema(segment), { minLength: 1, maxLength: 5 }), trailing: Arbitrary.schema(Schema.Literals(['', '/'])) }),
    ({ leading, segments, trailing }) => `${leading}${segments.join('/')}${trailing}`,
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const pureShell = Layer.effect(Shell, Shell.make({ processor })).pipe(
    Layer.provide(
        Layer.mergeAll(
            FileSystem.layerNoop({}),
            Layer.succeed(
                ChildProcessSpawner.ChildProcessSpawner,
                ChildProcessSpawner.make(() => Effect.die('spawn')),
            ),
        ),
    ),
);

const fieldOf = Effect.fnUntraced(function* (word: string) {
    const shell = yield* Shell;
    const script = yield* shell.read(`printf %s ${word}`, { dialect: Dialect.posix('sh', {}) });
    const node = Option.getOrThrow(Array.last(script.tree.nodes('Word')));
    const { expansion } = script.expand(node);
    const expanded = Option.getOrThrow(Option.liftPredicate(expansion, (held) => held._tag === 'Expanded'));
    return yield* Effect.fromOption(Array.head(expanded.fields));
});

const known = (value: string) => fieldOf(`'${value}'`);
const symbolic = (prefix: string, suffix: string) => fieldOf(`"${prefix}$$${suffix}"`);

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(pureShell)('field', (it) => {
    it.effect.prop(
        'resolves any non-empty known path from an absolute directory identically to POSIX path.resolve',
        { directory: absoluteDirectory, target: nonEmptyPath },
        Effect.fnUntraced(function* ({ directory, target }) {
            const [base, value] = yield* Effect.all([known(directory), known(target)]);
            assert.deepStrictEqual(value.resolve(base).text, Option.some(posix.resolve(directory, target)));
        }),
        { arbitrary: { runs: 100, seed: 2026 } },
    );

    it.effect(
        'keeps an empty path empty instead of resolving it to the working directory',
        Effect.fnUntraced(function* () {
            const [base, empty] = yield* Effect.all([known('/work'), known('')]);
            assert.deepStrictEqual(empty.resolve(base).text, Option.some(''));
        }),
    );

    it.effect(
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

    it.effect(
        'does not collapse a partial segment immediately preceding unknown text',
        Effect.fnUntraced(function* () {
            const [base, partial] = yield* Effect.all([known('/work/art'), symbolic('..', '.png')]);
            const resolved = partial.resolve(base);
            assert.deepStrictEqual([resolved.prefix, resolved.suffix, resolved.text], ['/work/art/..', '.png', Option.none()]);
        }),
    );

    it.effect(
        'leaves an unknown-leading path unchanged rather than assuming it is relative',
        Effect.fnUntraced(function* () {
            const [base, unknown] = yield* Effect.all([known('/work'), symbolic('', '.png')]);
            assert.deepStrictEqual(unknown.text, Option.none());
            assert.deepStrictEqual(unknown.resolve(base), unknown);
        }),
    );

    it.effect.each([
        { count: 0, expected: 'ink' },
        { count: 1, expected: 'nk' },
        { count: 3, expected: '' },
        { count: 5, expected: '' },
    ])(
        'drops $count code units from a known word to $expected',
        Effect.fnUntraced(function* ({ count, expected }) {
            const word = yield* known('ink');
            assert.deepStrictEqual(word.drop(count).text, Option.some(expected));
        }),
    );

    it.effect(
        'drops a flag prefix across adjacent text pieces without consuming unknown data',
        Effect.fnUntraced(function* () {
            const written = yield* fieldOf(`'--'output="pre$$.png"`);
            const trimmed = written.drop('--output='.length);
            assert.deepStrictEqual([trimmed.prefix, trimmed.suffix, trimmed.text], ['pre', '.png', Option.none()]);
            assert.deepStrictEqual(
                trimmed.pieces.filter(({ _tag }) => _tag === 'Unknown'),
                written.pieces.filter(({ _tag }) => _tag === 'Unknown'),
            );
        }),
    );

    it.effect(
        'returns no subtree for an empty path',
        Effect.fnUntraced(function* () {
            const empty = yield* known('');
            assert.deepStrictEqual(empty.subtree, Option.none());
        }),
    );

    it.effect.each([
        { directory: '/work', value: '/', expected: '/', included: ['/etc/passwd', '/.hidden'], excluded: ['relative/file'] },
        { directory: '/work', value: 'a[1]', expected: '/work/a[1]', included: ['/work/a[1]/file'], excluded: ['/work/a1/file'] },
        { directory: '/work', value: '/work/art/', expected: '/work/art', included: ['/work/art/page.png'], excluded: ['/work/artwork/page.png'] },
    ])(
        'builds a subtree glob matching descendants of $expected and excluding non-descendants',
        Effect.fnUntraced(function* ({ directory, value, expected, included, excluded }) {
            const [base, path, literal] = yield* Effect.all([known(directory), known(value), known(`${expected}/**`)]);
            const resolved = path.resolve(base);
            const subtree = Option.getOrThrow(resolved.subtree);
            assert.deepStrictEqual([subtree.treeRoot, resolved.treeRoot, literal.treeRoot], [Option.some(expected), Option.none(), Option.none()]);
            assert.deepStrictEqual(
                included.map((candidate) => subtree.matches(candidate)),
                included.map(() => Option.some(true)),
            );
            assert.deepStrictEqual(
                excluded.map((candidate) => subtree.matches(candidate)),
                excluded.map(() => Option.some(false)),
            );
        }),
    );

    it.effect(
        'preserves root and relative subtree matching after resolving against a base directory',
        Effect.fnUntraced(function* () {
            const [base, relative, root] = yield* Effect.all([known('/work/art'), known('ink'), known('/')]);
            const resolvedRelative = Option.getOrThrow(relative.subtree).resolve(base);
            const resolvedRoot = Option.getOrThrow(root.subtree).resolve(base);
            assert.deepStrictEqual(
                [resolvedRelative.treeRoot, resolvedRelative.matches('/work/art/ink/red/page.png'), resolvedRelative.matches('/work/art/paper/page.png'), resolvedRoot.treeRoot, resolvedRoot.matches('/etc/passwd'), resolvedRoot.matches('relative/file')],
                [Option.some('/work/art/ink'), Option.some(true), Option.some(false), Option.some('/'), Option.some(true), Option.some(false)],
            );
        }),
    );
});
