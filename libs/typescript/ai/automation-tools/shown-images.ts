import { posix } from 'node:path';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { ServerHandle } from '@rasm/mcp/server';
import { Array, Config, Context, Data, Effect, Equal, HashSet, Match, Number, Option, pipe, Predicate, Record, Result, Struct, Tuple } from 'effect';
import { McpSchema } from 'effect/ai';
import { Flag, GlobalFlag } from 'effect/cli';
import { SecureRandom } from 'effect/crypto';
import { Url } from 'effect/http';
import { AutomationToolsError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const CONJUNCTION = new Intl.ListFormat('en');

// --- [TYPES] ---------------------------------------------------------------------------

interface Image extends Pick<Instance, 'instance'>, Pick<typeof Capture.Image.Type, 'frame' | 'width' | 'height'> {
    readonly image: string;
    readonly windows: Array.NonEmptyReadonlyArray<number>;
    readonly bounds: Option.Option<ReturnType<typeof boundsOf>>;
    readonly whole: boolean;
}

class ShownImages extends Data.Class<{ readonly images: readonly Image[] }> {
    static readonly Current = Context.Reference<ShownImages>('@rasm/automation-tools/shown-images/Current', { defaultValue: () => new ShownImages({ images: [] }) });
    static readonly LongestSide = GlobalFlag.Setting('longest-side')({
        flag: Flag.Int('longest-side').pipe(Flag.withSchema(Capture.LongestSide), Flag.withFallbackConfig(Config.schema(Capture.LongestSide, ['longest', 'side'])), Flag.withDefault(1568), Flag.withDescription('Longest side in pixels of each image a view returns')),
    });
    static readonly movie = (into: URL, index: number) => (index === 0 ? into : pipe(posix.parse(into.pathname), ({ name, ...path }) => Url.setPathname(into, posix.format({ ...Struct.pick(path, ['root', 'dir', 'ext']), name: `${name}-${index}` }))));

    static readonly show = Effect.fnUntraced(function* (source: Capture['source'], taken: readonly (typeof Capture.Image.Type)[], { instance, state, before }: Pick<Instance, 'instance' | 'state'> & { readonly before: Instance['state'] }) {
        const [{ add }, handle, random] = yield* Effect.all([ToolCall, ServerHandle, SecureRandom.SecureRandom]);
        const final = boundsOf(state);
        const whole = source._tag === 'windows';
        const placed = yield* Effect.forEach(taken, (frame, index) =>
            Option.liftPredicate(frame.at === undefined || (index === taken.length - 1 && (!whole || Predicate.isTupleOf(source.numbers, 1))) ? frame.windows : [], Array.isReadonlyArrayNonEmpty).pipe(
                Option.map((windows) => {
                    const captured = HashSet.filter(boundsOf(before), ([number]) => windows.includes(number));
                    const bounds = Option.liftPredicate(captured, (held) => HashSet.isSubset(held, final) && windows.every((number) => HashSet.some(held, ([observed]) => number === observed)));
                    return Effect.map(random.uuidV4(), (image): Image => ({ image, instance, windows, bounds, whole, ...Struct.pick(frame, ['frame', 'width', 'height']) }));
                }),
                Effect.transposeOption,
            ),
        );
        yield* handle.update(ShownImages.Current, (held) => Array.getSomes(placed).reduce((images, image) => images.with(image), held));
        yield* Effect.forEach(taken, ({ png }) => add(McpSchema.ImageContent.make({ data: png, mimeType: 'image/png' })), { discard: true });
        return new Map(Array.zipWith(taken, placed, (frame, shown) => [frame, { ...Struct.omit(frame, ['png']), ...Option.match(shown, { onNone: () => ({}), onSome: Struct.pick(['image']) }) }] as const));
    });

    with(image: Image) {
        const kept = image.whole ? this.images.filter((held) => held.instance !== image.instance || Array.headNonEmpty(held.windows) !== Array.headNonEmpty(image.windows)) : this.images;
        return new ShownImages({ images: [...kept, image] });
    }

    screenPointOf({ instance, state }: Pick<Instance, 'instance' | 'state'>, { window, space }: { readonly window: Option.Option<number>; readonly space?: string | undefined }) {
        const visible = new Set(
            Instance.windows(state)
                .filter(({ onScreen }) => onScreen)
                .map(Struct.get('number')),
        );
        const preferring = (images: readonly Image[], test: (image: Image) => boolean) => Array.match(images.filter(test), { onEmpty: () => images, onNonEmpty: (preferred) => preferred });
        const owned = this.images.filter((each) => each.instance === instance && Option.match(window, { onNone: () => true, onSome: (number) => each.windows.includes(number) }));
        const newest = Record.values(Array.groupBy(owned, ({ windows }) => `${Array.headNonEmpty(windows)}`)).map((shown) => Option.getOrElse(Array.findLast(shown, Struct.get('whole')), () => Array.lastNonEmpty(shown)));
        const latest = preferring(preferring(newest, Struct.get('whole')), ({ windows }) => Option.match(window, { onNone: () => windows.some((number) => visible.has(number)), onSome: Equal.equals(Array.headNonEmpty(windows)) }));
        const current = Match.value(space).pipe(
            Match.when('screen', () => Result.succeed(Option.none<Image>())),
            Match.when(Predicate.isString, (id) =>
                Result.fromOption(
                    Array.findFirst(owned, ({ image }) => image === id),
                    () => McpSchema.InvalidParams.make({ message: `Image ${id} is unavailable for this target and window. Use view for a current image.` }),
                ).pipe(Result.map(Option.some)),
            ),
            Match.orElse(() =>
                Result.transposeMapOption(Option.liftPredicate(latest, Array.isReadonlyArrayNonEmpty), (images) =>
                    Result.liftPredicate(images, Predicate.isTupleOf(1), (several) => McpSchema.InvalidParams.make({ message: `in required among images of windows ${CONJUNCTION.format(several.map(({ windows }) => `${Array.headNonEmpty(windows)}`))}` })).pipe(Result.map(Array.headNonEmpty)),
                ),
            ),
            Result.flatMap(
                Result.transposeMapOption(
                    Result.liftPredicate(
                        ({ windows, bounds }: Image) => windows.some((number) => visible.has(number)) && Option.exists(bounds, HashSet.isSubset(boundsOf(state))),
                        ({ windows }) => AutomationToolsError.of({ _tag: 'StaleImage', windows }, instance),
                    ),
                ),
            ),
        );
        return ([x, y]: readonly [x: number, y: number], inside: typeof Number.isLessThan = Number.isLessThan) =>
            current.pipe(
                Result.flatMap(
                    Option.match({
                        onNone: () => Result.succeed({ at: Tuple.make(x, y), windows: Array.empty<number>() }),
                        onSome: ({ frame: [[left, top], [across, down]], width, height, windows }) =>
                            x >= 0 && y >= 0 && inside(x, width) && inside(y, height)
                                ? Result.succeed({ at: Tuple.make(left + (x * across) / width, top + (y * down) / height), windows: [...windows] })
                                : Result.fail(McpSchema.InvalidParams.make({ message: `point ${x},${y} outside image of ${width} by ${height} pixels` })),
                    }),
                ),
                Result.map(({ at, windows }) => ({ at, windows: Option.match(window, { onNone: () => windows, onSome: Array.of }), window: Option.firstSomeOf([window, Option.map(Option.liftPredicate(windows, Predicate.isTupleOf(1)), Array.headNonEmpty)]) })),
            );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const boundsOf = (state: Instance['state']) => HashSet.fromIterable(Instance.windows(state).map(({ number, frame, onScreen }) => Tuple.make(number, frame, onScreen)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShownImages };
