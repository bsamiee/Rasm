import { AxisFlags, StyleTag } from '@rasm/harfbuzz/types';
import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Cache, Context, Data, Duration, Effect, Equal, Exit, Hash, Layer, Number, Option, Order, Record, Schema, Scope, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { woff2Decode, woffDecode } from 'woff-lib/decode';
import { TypesettingError } from '#/errors';
import { FontFace } from '#/font/face';
import { FontNames } from '#/font/names';
import { StyleAttributes } from '#/font/style-attributes';
import { FontTables } from '#/font/tables';

// --- [VALUES] --------------------------------------------------------------------------

const Capacity = Context.Reference<number>('@rasm/typesetting/font/loader/Capacity', { defaultValue: () => 64 });
const CONTAINERS: Record.ReadonlyRecord<string, (data: Uint8Array) => Promise<Uint8Array>> = { wOFF: woffDecode, wOF2: woff2Decode };
const UNMOVED: Record.ReadonlyRecord<string, number> = {};

// --- [TYPES] ---------------------------------------------------------------------------

type Coordinates = Record.ReadonlyRecord<string, number>;
type Selection = { readonly postscriptName?: string; readonly variations?: Coordinates; readonly coordinates?: readonly number[]; readonly size?: number };

class FontLoader extends Context.Service<FontLoader>()('@rasm/typesetting/font/loader/FontLoader', {
    make: Effect.gen(function* () {
        const digest = yield* Digest.Digest;
        const scope = yield* Scope.Scope;
        const faces = yield* Cache.makeWith((request: Request) => read(request).pipe(Effect.provideService(Digest.Digest, digest)), { capacity: yield* Capacity, timeToLive: lifetime });
        const subsetter = yield* Effect.promise(() => import('#/font/subset')).pipe(
            Effect.flatMap(({ FontSubset }) => FontSubset),
            Scope.provide(scope),
            Effect.cachedWithTTL(lifetime),
        );
        return {
            open: Effect.fn('FontLoader.open')(function* (data: Uint8Array, selection: Selection = {}) {
                return yield* Cache.get(faces, new Request({ digest: yield* digest.digestHex(Digest.sha256, data), selection, bytes: data }));
            }),
            subset: Effect.fn('FontLoader.subset')(function* (face: FontFace, plan: (typeof FontFace.SubsetPlan)['Encoded'] = {}) {
                const file = yield* subsetter;
                return yield* file(face, plan);
            }),
        };
    }),
}) {
    static readonly Capacity = Capacity;
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide(Digest.layerWebCrypto));
}

class Request extends Data.Class<{ readonly digest: string; readonly selection: Selection; readonly bytes: Uint8Array }> {
    [Equal.symbol](that: Equal.Equal) {
        return that instanceof Request && this.digest === that.digest && Equal.equals(this.selection, that.selection);
    }

    [Hash.symbol]() {
        return Hash.structureKeys(this, ['digest', 'selection']);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGenerated = Schema.decodeUnknownOption(FontNames.Generated);
const lifetime = <A, E>(exit: Exit.Exit<A, E>) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);

const read = Effect.fnUntraced(function* ({ bytes, selection: { postscriptName, size, variations = {}, coordinates = [] } }: Request) {
    const subject = postscriptName ?? 'default face';
    const decode = CONTAINERS[String.fromCodePoint(...bytes.subarray(0, 4))];
    const data = decode === undefined ? bytes : yield* Effect.tryPromise({ try: () => decode(bytes), catch: TypesettingError.from({ _tag: 'Unreadable' }, subject) });
    const members = yield* Effect.forEach(yield* FontTables.members(data, subject), (handle, index) =>
        Effect.gen(function* () {
            const names = FontNames.of(handle, Option.getOrElse(yield* FontTables.names(handle, subject), Array.empty));
            const infos = Array.sortWith(Record.values(handle.getAxisInfos()), Struct.get('axisIndex'), Order.Number);
            const tags = infos.map(Struct.get('tag'));
            const axesOf = (values: readonly number[]) => Record.fromEntries(Array.zip(tags, values));
            const ownName = names.find('postscriptName');
            const instances = yield* Effect.forEach(handle.namedInstances(), (record) => Effect.map(names.namedInstance(record), (instance) => ({ ...instance, variations: axesOf(record.coordinates) })));
            const base = { names: { postscriptName: ownName, fullName: names.find('fullName'), style: names.find('style') }, keys: Option.toArray(ownName), variations: UNMOVED };
            return { index, handle, names, infos, tags, axesOf, base, instances };
        }),
    );
    const rows = members.flatMap((member) => [member.base, ...member.instances].map((row) => ({ ...row, member })));
    const generated = (name: string) =>
        Option.flatMap(decodeGenerated(name), (parsed) =>
            Option.map(
                Array.findFirst(members, ({ names, tags }) => Option.contains(names.prefix(), parsed.prefix) && Record.keys(parsed.variations).every((tag) => tags.includes(tag))),
                (member) => ({ member, variations: parsed.variations, names: undefined }),
            ),
        );
    const selected = (name: string) =>
        Array.findFirst(rows, (row) => Array.containsWith(SearchMatcher.default.equivalence)(row.keys, name)).pipe(
            Option.orElse(() => generated(name)),
            Effect.fromOption(() => SearchError.of({ _tag: 'Missing' }, 'face or instance', undefined, { query: name, candidates: rows.flatMap((row) => Option.toArray(row.names.postscriptName)) })),
        );
    const single = Effect.map(lookup(members, { subject: 'face in collection', names: ({ base: { names }, index }) => [Option.getOrElse(names.postscriptName, () => `face ${index}`)] }), (member) => ({ member, variations: UNMOVED, names: member.base.names }));
    const { member, variations: instanceVariations, names: own } = yield* postscriptName === undefined ? single : selected(postscriptName);
    const { handle, names, infos, index } = member;
    const overrides: Coordinates = { ...(size !== undefined && { [StyleTag.OPTICAL_SIZE]: size }), ...member.axesOf(coordinates), ...variations };
    const axes = infos.map(({ tag, nameId, flags, min, default: origin, max }) => {
        const value = Number.clamp(overrides[tag] ?? instanceVariations[tag] ?? origin, { minimum: min, maximum: max });
        const pinned = overrides[tag] !== undefined || (tag !== StyleTag.OPTICAL_SIZE && instanceVariations[tag] !== undefined);
        return { tag, name: names.findById(nameId), default: origin, value, ...(pinned ? { min: value, max: value } : { min, max }), hidden: (flags & AxisFlags.HIDDEN) !== 0 };
    });
    const tables = yield* FontTables.read(handle, subject);
    const styles = new StyleAttributes({
        values: Option.toArray(tables.styles).flatMap(({ values }) => values.flatMap(({ nameId, ...value }) => Option.toArray(names.findById(nameId)).map((name) => ({ ...value, name })))),
        fallback: Option.flatMap(tables.styles, ({ fallbackId }) => Option.flatMap(fallbackId, (id) => names.findById(id))),
    });
    const picked = own === undefined ? [] : [{ names: own, variations: instanceVariations }];
    const origin = { names: member.base.names, variations: Record.fromIterableWith(axes, (axis) => [axis.tag, axis.default]) };
    const identity = Array.findFirst([...picked, origin, ...member.instances], (row) => axes.every(({ tag, value }) => Option.exists(Record.get(row.variations, tag), (coordinate) => styles.same(coordinate, value))));
    const identityNames = yield* Option.match(identity, {
        onSome: (row) => Effect.succeed(row.names),
        onNone: () =>
            Effect.map(
                names.generated(
                    Record.fromIterableWith(
                        axes.filter((axis) => !styles.same(axis.value, axis.default)),
                        ({ tag, value }) => [tag, value],
                    ),
                ),
                (name) => ({ postscriptName: name, fullName: Option.none<string>(), style: Option.none<string>() }),
            ),
    });
    return Equal.byReferenceUnsafe(
        new FontFace({ ...identityNames, family: names.find('family'), version: names.find('version'), handle, names, sfnt: { data, index }, tables, styles, axes, namedInstances: member.instances.map((row) => ({ style: row.names.style, postscriptName: row.names.postscriptName, variations: row.variations })) }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontLoader };
