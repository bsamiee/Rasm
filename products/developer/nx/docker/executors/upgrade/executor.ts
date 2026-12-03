import { join } from 'node:path';
import { Dry } from '@rasm/nx/release';
import { dried, executor, spawned } from '@rasm/nx/runtime';
import { Array, Cause, Effect, FileSystem, Option, Order, Record, Schema, String } from 'effect';
import { Composer, CST, Parser, Scalar, YAMLMap } from 'yaml';
import { Imaged } from '#/plugin';

// --- [CONSTANTS] -----------------------------------------------------------------------

const IMAGES = ['nx', 'metadata', 'docker', 'images'] as const;
const SHAPE = /^(?<lead>v?)(?<numbers>\d+(?:\.\d+)*)(?<tail>.*)$/u;

// --- [MODELS] --------------------------------------------------------------------------

const Upgrade = Dry.annotate({
    title: 'Upgrade',
    description: `Moves the tag of each image ${IMAGES.join('.')} of the project's package.json names to the newest tag regctl tag ls lists for its repository in the same form, the same leading v, count of version numbers, and text after them, rewriting each reference in place; under a dry run prints each move and writes nothing`,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const byNumbers = Order.mapInput(Order.Array(Order.Number), ({ numbers }: { readonly numbers: readonly number[] }) => numbers);

const shaped = (tag: string) => Option.map(Option.fromNullishOr(SHAPE.exec(tag)?.groups), ({ lead = '', numbers = '', tail = '' }) => ({ tag, lead, tail, numbers: numbers.split('.').map(Number) }));

const newest = (current: { readonly lead: string; readonly tail: string; readonly numbers: readonly number[] }, tags: readonly string[]) =>
    Array.match(
        Array.getSomes(tags.map(shaped)).filter((other) => other.lead === current.lead && other.tail === current.tail && other.numbers.length === current.numbers.length && Order.isGreaterThan(byNumbers)(other, current)),
        { onEmpty: Option.none, onNonEmpty: (newer) => Option.some(Array.max(newer, byNumbers)) },
    );

const parsed = (reference: string) => {
    const at = reference.lastIndexOf(':');
    return at > reference.lastIndexOf('/') ? Option.map(shaped(reference.slice(at + 1)), (current) => ({ repository: reference.slice(0, at), current })) : Option.none();
};

const scalar = (root: unknown, path: readonly string[]) =>
    Option.flatMapNullishOr(
        Option.liftPredicate(
            path.reduce<unknown>((node, key) => (node instanceof YAMLMap ? node.get(key) : undefined), root),
            (node: unknown): node is Scalar => node instanceof Scalar,
        ),
        ({ srcToken }) => srcToken,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Upgrade, function* ({ dryRun }, context) {
    const [fs, dry] = yield* Effect.all([FileSystem.FileSystem, dried(dryRun)]);
    const { root } = (yield* Effect.flatMap(Effect.fromNullishOr(context.projectName), (project) => Effect.fromNullishOr(context.projectGraph.nodes[project]))).data;
    const file = join(root, 'package.json');
    const text = yield* fs.readFileString(join(context.root, file));
    const images = (yield* Schema.decodeEffect(Imaged)(text)).nx?.metadata?.docker?.images ?? {};
    const pins = Array.getSomes(Record.collect(images, (name, reference) => Option.map(parsed(reference), (pin) => ({ name, ...pin }))));
    const [listed, failures] = yield* Effect.partition(pins, (pin) => Effect.map(spawned(['regctl', 'tag', 'ls', pin.repository], { cwd: context.root }), (stdout) => ({ ...pin, tags: String.split(String.trim(stdout), '\n') })), { concurrency: 'unbounded' });
    const moves = Array.getSomes(listed.map(({ name, repository, current, tags }) => Option.map(newest(current, tags), (to) => ({ name, from: `${repository}:${current.tag}`, to: `${repository}:${to.tag}` }))));
    yield* Effect.forEach(moves, ({ name, from, to }) => Effect.logInfo(`${name} ${from} -> ${to} in ${file}`), { discard: true });
    yield* Effect.forEach(failures, (failure) => Effect.logError(failure), { discard: true });
    const tokens = Array.fromIterable(new Parser().parse(text));
    const document = yield* Effect.fromOption(Array.head(Array.fromIterable(new Composer({ keepSourceTokens: true }).compose(tokens))));
    const edits = yield* Effect.forEach(moves, ({ name, to }) =>
        Effect.map(
            Effect.fromOption(scalar(document.value, [...IMAGES, name]), () => new Cause.NoSuchElementError(`${file} holds no image ${name} at ${IMAGES.join('.')}`)),
            (token) => [token, to] as const,
        ),
    );
    const written = Effect.forEach(edits, ([token, value]) => Effect.sync(() => CST.setScalarValue(token, value)), { discard: true }).pipe(Effect.andThen(() => fs.writeFileString(join(context.root, file), tokens.map((token) => CST.stringify(token)).join(''))));
    yield* Effect.when(written, Effect.succeed(Array.isReadonlyArrayNonEmpty(edits) && !dry));
    return { success: Array.isReadonlyArrayEmpty(failures) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Upgrade };
