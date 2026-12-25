import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, SchemaTransformation, String, Struct } from 'effect';
import { Color } from '#/color';
import { Palette } from '#/theme/palette';

// --- [VALUES] --------------------------------------------------------------------------

const SPACES = Record.fromIterableBy([spaces.sRGB, spaces.sRGB_Linear, spaces.HSL, spaces.HWB, spaces.Lab, spaces.LCH, spaces.OKLab, spaces.OKLCH, spaces.P3, spaces.A98RGB, spaces.ProPhoto, spaces.REC_2020, spaces.XYZ_D65, spaces.XYZ_D50], ({ cssId }) => cssId);

const { kind: Kind, value: Value } = Palette.Swatch.fields;

// --- [TYPES] ---------------------------------------------------------------------------

type Node = Record.ReadonlyRecord<string, unknown>;

type Token = { readonly name: string; readonly node: Node; readonly type: string | undefined };

const Component = Schema.Union([Schema.Finite, Schema.Literal('none')]).pipe(Schema.decodeTo(Schema.NullOr(Schema.Finite), { decode: SchemaGetter.transform((value) => (value === 'none' ? null : value)), encode: SchemaGetter.transform((value) => value ?? 'none') }));

const Body = Schema.Struct({ $value: Schema.Struct({ colorSpace: Schema.String, components: Schema.Tuple([Component, Component, Component]), alpha: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))) }), $extensions: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) });

const Extension = Schema.Struct({ kind: Schema.optionalKey(Kind.schema), device: Schema.optionalKey(Schema.Union([Value.cases.Cmyk, Value.cases.Gray])) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBody = Schema.decodeUnknownOption(Body);

const decodeExtension = Schema.decodeUnknownOption(Extension);

const decodeAlias = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['{', Schema.String, '}']));

const typed = (node: unknown, inherited: string | undefined) => (Predicate.isReadonlyObject(node) && Predicate.isString(node['$type']) ? node['$type'] : inherited);

const tokensOf = (node: Node, type: string | undefined, prefix = ''): readonly Token[] =>
    Record.has(node, '$value')
        ? [{ name: prefix, node, type }]
        : Record.toEntries(node)
              .filter(([key]) => key === '$root' || !key.startsWith('$'))
              .flatMap(([key, child]) => tokensOf(Predicate.isReadonlyObject(child) ? child : { $value: child }, typed(child, type), key === '$root' ? prefix : [prefix, key].filter(String.isNonEmpty).join('.')));

const resolve = (token: Token, index: ReadonlyMap<string, Token>, seen: readonly string[] = []): Option.Option<Token> =>
    Option.match(decodeAlias(token.node['$value']), {
        onNone: () => Option.some(token),
        onSome: ([, path]) =>
            Option.fromUndefinedOr(seen.includes(path) ? undefined : index.get(path)).pipe(
                Option.flatMap((target) => resolve(target, index, [...seen, path])),
                Option.map((target) => ({ ...token, node: { ...token.node, $value: target.node['$value'] }, type: token.type ?? target.type })),
            ),
    });

const toSwatch = ({ name, node }: Token, extension: string | undefined) =>
    Option.gen(function* () {
        const { $value, $extensions } = yield* decodeBody(node);
        const space = yield* Record.get(SPACES, $value.colorSpace);
        const { kind = 'process', device = Value.cases.Color.make({ color: Color.of(space, $value.components, $value.alpha) }) } = yield* decodeExtension(extension === undefined ? {} : ($extensions?.[extension] ?? {}));
        return Palette.Swatch.make({ name, value: device, kind });
    });

const toPalette = (document: Node, extension: string | undefined): Option.Option<Palette> => {
    const type = typed(document, undefined);
    const index = new Map(tokensOf(document, type).map((token) => [token.name, token] as const));
    const swatches = (tokens: readonly Token[]) =>
        Option.all(tokens.map((token) => Option.filter(resolve(token, index), ({ type: concrete }) => concrete !== undefined))).pipe(Option.flatMap((resolved) => Option.all(resolved.filter(({ type: concrete }) => concrete === 'color').map((token) => toSwatch(token, extension)))));
    const [groups, tokens] = Array.partition(
        Record.toEntries(document).filter(([key]) => !key.startsWith('$')),
        ([name, node]) => (Predicate.isReadonlyObject(node) && !Record.has(node, '$value') ? Result.succeed({ name, node }) : Result.fail([name, node] as const)),
    );
    return Option.gen(function* () {
        const held = yield* Option.all(groups.map(({ name, node }) => Option.map(swatches(tokensOf(node, typed(node, type))), (found) => ({ name, swatches: found, type: typed(node, type) }))));
        return Palette.make({
            ...Option.match(Option.liftPredicate(document['$description'], Predicate.isString), { onNone: () => ({}), onSome: (name) => ({ name }) }),
            swatches: yield* swatches(tokensOf(Record.fromEntries(tokens), type)),
            groups: held.filter((group) => group.type === 'color' || Array.isArrayNonEmpty(group.swatches)).map(Struct.omit(['type'])),
        });
    });
};

const toToken = ({ value, kind }: Palette['swatches'][number], extension: string | undefined) => {
    const { color, device } = Value.match(value, {
        Color: ({ color: shown }) => ({ color: shown, device: undefined }),
        Cmyk: (cmyk) => ({ color: Color.of(spaces.sRGB, [(1 - cmyk.c) * (1 - cmyk.k), (1 - cmyk.m) * (1 - cmyk.k), (1 - cmyk.y) * (1 - cmyk.k)]), device: cmyk }),
        Gray: (gray) => ({ color: Color.of(spaces.sRGB, [gray.gray, gray.gray, gray.gray]), device: gray }),
    });
    const { space, coords, alpha } = Record.has(SPACES, color.space.cssId) ? color : color.to(spaces.sRGB);
    return { $type: 'color', $value: { colorSpace: space.cssId, components: coords.map((coord) => coord ?? 'none'), ...(alpha !== null && alpha !== 1 && { alpha }), hex: color.withAlpha(1).toHex() }, ...(extension !== undefined && { $extensions: { [extension]: { kind, ...(device !== undefined && { device }) } } }) };
};

const isNamed = (names: readonly string[]) => new Set(names.filter((name) => String.isNonEmpty(name) && !name.startsWith('$'))).size === names.length;

const Dtcg = ({ extension, indent }: { readonly extension?: string | undefined; readonly indent?: number | undefined } = {}) =>
    Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown), { space: indent }).pipe(
        Schema.decodeTo(
            Schema.toType(Palette),
            SchemaTransformation.transformEffect({
                decode: (document, options) => Effect.fromOption(toPalette(document, extension)).pipe(Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: 'DTCG color tokens whose aliases resolve' }, document, options))),
                encode: ({ name, swatches, groups }, options) => {
                    const tokens = (held: Palette['swatches']) => Record.fromIterableWith(held, (swatch) => [swatch.name, toToken(swatch, extension)]);
                    return [[...swatches, ...groups], ...groups.map((group) => group.swatches)].every((scope) => isNamed(scope.map(Struct.get('name'))))
                        ? Effect.succeed({ ...(name !== undefined && { $description: name }), ...tokens(swatches), ...Record.fromIterableWith(groups, (group) => [group.name, { $type: 'color', ...tokens(group.swatches) }]) })
                        : Effect.fail(new SchemaIssue.InvalidValue({ expected: 'swatches of distinct names without a leading $' }, swatches, options));
                },
            }),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dtcg };
