import { posix } from 'node:path';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Handle } from '@rasm/mcp/handle';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Context, Data, Effect, Equal, Match, Number, Option, pipe, Predicate, Result, Struct, Tuple } from 'effect';
import { McpSchema } from 'effect/ai';
import { SecureRandom } from 'effect/crypto';
import { Url } from 'effect/http';
import { AutomationToolsError } from '#/errors';
import { TargetState } from '#/target-state';

// --- [VALUES] --------------------------------------------------------------------------

const CONJUNCTION = new Intl.ListFormat('en');

// --- [TYPES] ---------------------------------------------------------------------------

interface Image extends Pick<Instance, 'instance'>, Pick<typeof Capture.Image.Type, 'frame' | 'width' | 'height'> {
    readonly image: string;
    readonly watch: Option.Option.Value<ReturnType<AutomationClient['Service']['watchId']>>;
    readonly requested: bigint;
    readonly windows: Array.NonEmptyReadonlyArray<number>;
    readonly documentUrl: string | undefined;
    readonly bounds: ReturnType<typeof boundsOf>;
    readonly isWholeWindow: boolean;
}

class ShownImages extends Data.Class<{ readonly next: bigint; readonly images: readonly Image[] }> {
    static readonly Current = Context.Reference<ShownImages>('@rasm/automation-tools/shown-images/Current', { defaultValue: () => new ShownImages({ next: 0n, images: [] }) });

    static readonly reserve = Handle.use((handle) => handle.modify(ShownImages.Current, (current) => [current.next, new ShownImages({ ...current, next: current.next + 1n })] as const));
    static readonly movieUrl = (movie: URL, index: number) => (index === 0 ? movie : pipe(posix.parse(movie.pathname), ({ name, ...path }) => Url.setPathname(movie, posix.format({ ...Struct.pick(path, ['root', 'dir', 'ext']), name: `${name}-${index}` }))));
    static readonly add = (png: Uint8Array) => ToolCall.use(({ addContent }) => addContent(McpSchema.ImageContent.make({ data: png, mimeType: 'image/png' })));

    static readonly show = Effect.fnUntraced(function* <E>(
        instance: Instance['instance'],
        {
            source,
            documentUrl,
            frames,
            watch,
            opening,
            requested,
            before,
            after,
            recorded = false,
        }: {
            readonly source: Capture['source'];
            readonly documentUrl?: string | undefined;
            readonly frames: readonly Result.Result<typeof Capture.Image.Type, E>[];
            readonly watch: Option.Option<Image['watch']>;
            readonly opening?: number | undefined;
            readonly requested: bigint;
            readonly before: Instance['state'];
            readonly after: Instance['state'] | undefined;
            readonly recorded?: boolean;
        },
    ) {
        const [client, handle, random] = yield* Effect.all([AutomationClient, Handle, SecureRandom.SecureRandom]);
        const isWholeWindow = source._tag === 'windows';
        const last = frames.findLastIndex(Result.isSuccess);
        const keep = Effect.fnUntraced(function* ({ document = documentUrl, ...frame }: Pick<typeof Capture.Image.Type, 'frame' | 'width' | 'height' | 'document'>, windows: Image['windows'], held: Image['watch']) {
            const image = yield* random.uuidV4();
            const subject = { windows, documentUrl };
            const unchanged = Option.filter(boundsOf(before, subject), (still) => (documentUrl === undefined || document === documentUrl) && Option.contains(boundsOf(after, subject), still));
            return yield* Effect.gen(function* () {
                const target = yield* handle.get(TargetState.Current);
                return yield* handle.modify(ShownImages.Current, (current): readonly [{ readonly image?: string }, ShownImages] => {
                    const isHeld = Option.contains(client.watchId(instance), held) && (opening === undefined ? target.hasLease('using', instance) : target.isTarget(instance, opening));
                    const bounds = Option.filter(unchanged, (still) => recorded || Option.exists(client.instances.latest, (rows) => Option.exists(rows.get(instance), (row) => Option.contains(boundsOf(row.state, subject), still))));
                    const isLatest = !current.images.some((each) => each.instance === instance && each.requested > requested && each.windows.some((number) => windows.includes(number)));
                    return isHeld && isLatest ? [Option.isSome(bounds) ? { image } : {}, current.with({ image, instance, watch: held, requested, bounds, isWholeWindow, ...subject, ...frame })] : [{}, current];
                });
            }).pipe(Effect.tx);
        });
        return yield* Effect.forEach(frames, (read, index) =>
            Effect.result(
                Effect.gen(function* () {
                    const { png, ...image } = yield* Effect.fromResult(read);
                    yield* ShownImages.add(png);
                    const takesPixels = image.at === undefined || (index === last && (!isWholeWindow || Predicate.isTupleOf(source.numbers, 1)));
                    const reference = yield* takesPixels && Option.isSome(watch) && Array.isReadonlyArrayNonEmpty(image.windows) ? keep(Struct.pick(image, ['frame', 'width', 'height', 'document']), image.windows, watch.value) : Effect.succeed({});
                    return { ...image, ...reference };
                }),
            ),
        );
    });

    with(image: Image) {
        const isReplaced = ({ instance, requested, windows, isWholeWindow }: Image) => image.isWholeWindow && isWholeWindow && instance === image.instance && requested !== image.requested && Array.headNonEmpty(windows) === Array.headNonEmpty(image.windows) && windows.every((number) => image.windows.includes(number));
        return new ShownImages({ next: this.next, images: [...this.images.filter(Predicate.not(isReplaced)), image] });
    }

    screenPointOf({ watch, instance, state, latest }: Pick<Image, 'watch' | 'instance'> & { readonly state: Instance['state']; readonly latest: Instance['state'] | undefined }, { window, space }: { readonly window: Option.Option<number>; readonly space?: string | undefined }) {
        const visible = new Set(Instance.windows(state).filter(Struct.get('onScreen')).map(Struct.get('number')));
        const candidates = this.images.filter((each) => each.instance === instance && Option.match(window, { onNone: () => true, onSome: (number) => each.windows.includes(number) }));
        const isUsable = (image: Image) => Equal.equals(image.watch, watch) && Option.isSome(image.bounds) && image.windows.some((number) => visible.has(number)) && [state, latest].every((each) => Equal.equals(boundsOf(each, image), image.bounds));
        const preferred = () => {
            const affected = Option.match(window, { onNone: () => Array.dedupe(candidates.flatMap(Struct.get('windows'))), onSome: Array.of });
            const showing = affected.filter((number) => visible.has(number));
            const images = Array.getSomes(
                (showing.length > 0 ? showing : affected).map((number) => {
                    const holding = candidates.filter(({ windows }) => windows.includes(number));
                    const whole = Array.findLast(holding, (each) => each.isWholeWindow && Array.headNonEmpty(each.windows) === number && isUsable(each));
                    const newest = Array.last(holding);
                    return Option.exists(newest, isUsable) ? Option.orElse(whole, () => newest) : newest;
                }),
            );
            return Option.match(Array.findFirst(images, Predicate.not(isUsable)), { onNone: () => Array.dedupe(images), onSome: Array.of });
        };
        const current = Match.value(space).pipe(
            Match.when('screen', () => Result.succeed(Option.none<Image>())),
            Match.when(Predicate.isString, (id) =>
                Result.fromOption(
                    Array.findFirst(candidates, ({ image }) => image === id),
                    () => McpSchema.InvalidParams.make({ message: `Image ${id} is unavailable for this target and window. Use view for a current image.` }),
                ).pipe(Result.map(Option.some)),
            ),
            Match.orElse(() =>
                Result.transposeMapOption(Option.liftPredicate(preferred(), Array.isReadonlyArrayNonEmpty), (images) =>
                    Result.liftPredicate(images, Predicate.isTupleOf(1), (several) => McpSchema.InvalidParams.make({ message: `in required among images of windows ${CONJUNCTION.format(several.map(({ windows }) => `${Array.headNonEmpty(windows)}`))}` })).pipe(Result.map(Array.headNonEmpty)),
                ),
            ),
            Result.flatMap(Result.transposeMapOption(Result.liftPredicate(isUsable, ({ windows }) => AutomationToolsError.of({ _tag: 'StaleImage', windows }, instance)))),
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

const boundsOf = (state: Instance['state'] | undefined, { windows, documentUrl }: Pick<Image, 'windows' | 'documentUrl'>) =>
    Option.all(windows.map((number, index) => Array.findFirst(state === undefined ? [] : Instance.windows(state), (row) => row.number === number && (index > 0 || documentUrl === undefined || row.document === documentUrl)).pipe(Option.map(Struct.pick(['number', 'frame', 'onScreen'])))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShownImages };
