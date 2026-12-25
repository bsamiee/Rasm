import { posix } from 'node:path';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { Capture } from '@rasm/macos-automation/capture';
import { Handle } from '@rasm/mcp/handle';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Context, Data, Effect, HashSet, Match, Number, Option, pipe, Predicate, Record, Result, Struct, Tuple } from 'effect';
import { McpSchema } from 'effect/ai';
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
    readonly isWholeWindow: boolean;
}

class ShownImages extends Data.Class<{ readonly images: readonly Image[] }> {
    static readonly Current = Context.Reference<ShownImages>('@rasm/automation-tools/shown-images/Current', { defaultValue: () => new ShownImages({ images: [] }) });
    static readonly movieUrl = (movie: URL, index: number) => (index === 0 ? movie : pipe(posix.parse(movie.pathname), ({ name, ...path }) => Url.setPathname(movie, posix.format({ ...Struct.pick(path, ['root', 'dir', 'ext']), name: `${name}-${index}` }))));

    static readonly add = (png: Uint8Array) => ToolCall.use(({ addContent }) => addContent(McpSchema.ImageContent.make({ data: png, mimeType: 'image/png' })));

    static readonly show = Effect.fnUntraced(function* <E>(source: Capture['source'], images: readonly Result.Result<typeof Capture.Image.Type, E>[], { instance, state, before }: Pick<Instance, 'instance' | 'state'> & { readonly before: Instance['state'] }) {
        const [handle, random] = yield* Effect.all([Handle, SecureRandom.SecureRandom]);
        const isWholeWindow = source._tag === 'windows';
        const last = images.findLastIndex(Result.isSuccess);
        const keep = Effect.fnUntraced(function* ({ frame, width, height }: Pick<Image, 'frame' | 'width' | 'height'>, windows: Image['windows']) {
            const image = yield* random.uuidV4();
            const captured = HashSet.filter(boundsOf(before), ([number]) => windows.includes(number));
            const boundsAfter = boundsOf(state);
            const bounds = Option.liftPredicate(captured, (windowBounds) => HashSet.isSubset(windowBounds, boundsAfter) && windows.every((number) => HashSet.some(windowBounds, ([each]) => number === each)));
            yield* handle.update(ShownImages.Current, (current) => current.with({ image, instance, windows, bounds, isWholeWindow, frame, width, height }));
            return { image };
        });
        const place = Effect.fnUntraced(function* ({ png, ...image }: typeof Capture.Image.Type, index: number) {
            yield* ShownImages.add(png);
            const takesPixels = image.at === undefined || (index === last && (!isWholeWindow || Predicate.isTupleOf(source.numbers, 1)));
            const reference = yield* takesPixels && Array.isReadonlyArrayNonEmpty(image.windows) ? keep(image, image.windows) : Effect.succeed({});
            return { ...image, ...reference };
        });
        return yield* Effect.forEach(images, (read, index) =>
            Effect.fromResult(read).pipe(
                Effect.flatMap((image) => place(image, index)),
                Effect.result,
            ),
        );
    });

    with(image: Image) {
        const otherImages = image.isWholeWindow ? this.images.filter(({ instance, windows }) => instance !== image.instance || Array.headNonEmpty(windows) !== Array.headNonEmpty(image.windows)) : this.images;
        return new ShownImages({ images: [...otherImages, image] });
    }

    screenPointOf({ instance, state }: Pick<Instance, 'instance' | 'state'>, { window, space }: { readonly window: Option.Option<number>; readonly space?: string | undefined }) {
        const visible = new Set(
            Instance.windows(state)
                .filter(({ onScreen }) => onScreen)
                .map(Struct.get('number')),
        );
        const preferMatching = (images: readonly Image[], test: (image: Image) => boolean) => Array.match(images.filter(test), { onEmpty: () => images, onNonEmpty: (preferred) => preferred });
        const candidates = this.images.filter((each) => each.instance === instance && Option.match(window, { onNone: () => true, onSome: (number) => each.windows.includes(number) }));
        const newest = Record.values(Array.groupBy(candidates, ({ windows }) => `${Array.headNonEmpty(windows)}`)).map((group) => Option.getOrElse(Array.findLast(group, Struct.get('isWholeWindow')), () => Array.lastNonEmpty(group)));
        const latest = Option.match(window, { onNone: () => preferMatching(newest, ({ windows }) => windows.some((number) => visible.has(number))), onSome: (windowNumber) => preferMatching(preferMatching(newest, Struct.get('isWholeWindow')), ({ windows }) => Array.headNonEmpty(windows) === windowNumber) });
        const current = Match.value(space).pipe(
            Match.when('screen', () => Result.succeed(Option.none<Image>())),
            Match.when(Predicate.isString, (id) =>
                Result.fromOption(
                    Array.findFirst(candidates, ({ image }) => image === id),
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
        return ([x, y]: readonly [x: number, y: number], isInside: typeof Number.isLessThan = Number.isLessThan) =>
            current.pipe(
                Result.flatMap(
                    Option.match({
                        onNone: () => Result.succeed({ point: Tuple.make(x, y), windows: Array.empty<number>() }),
                        onSome: ({ frame: [[left, top], [frameWidth, frameHeight]], width, height, windows }) =>
                            x >= 0 && y >= 0 && isInside(x, width) && isInside(y, height)
                                ? Result.succeed({ point: Tuple.make(left + (x * frameWidth) / width, top + (y * frameHeight) / height), windows: [...windows] })
                                : Result.fail(McpSchema.InvalidParams.make({ message: `point ${x},${y} outside image of ${width} by ${height} pixels` })),
                    }),
                ),
                Result.map(({ point, windows }) => ({ point, windows: Option.match(window, { onNone: () => windows, onSome: Array.of }), window: Option.firstSomeOf([window, Option.map(Option.liftPredicate(windows, Predicate.isTupleOf(1)), Array.headNonEmpty)]) })),
            );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const boundsOf = (state: Instance['state']) => HashSet.fromIterable(Instance.windows(state).map(({ number, frame, onScreen }) => Tuple.make(number, frame, onScreen)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShownImages };
