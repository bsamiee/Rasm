import { Array, Filter, Option, Predicate, Record, Result, Schema, SchemaGetter, Struct } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/error';
import { Palette } from '#/palette';
import type { Space } from '#/space';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DTCG_TO_SPACE = {
    srgb: 'srgb',
    'srgb-linear': 'srgb-linear',
    hsl: 'hsl',
    hwb: 'hwb',
    lab: 'lab',
    lch: 'lch',
    oklab: 'oklab',
    oklch: 'oklch',
    'display-p3': 'p3',
    'a98-rgb': 'a98rgb',
    'prophoto-rgb': 'prophoto',
    rec2020: 'rec2020',
    'xyz-d65': 'xyz-d65',
    'xyz-d50': 'xyz-d50',
} as const satisfies Record.ReadonlyRecord<string, (typeof Space.Id)['Type']>;

const SPACE_TO_DTCG = new Map<(typeof Space.Id)['Type'], keyof typeof DTCG_TO_SPACE>(Record.toEntries(DTCG_TO_SPACE).map(([dtcg, space]) => [space, dtcg]));

// --- [MODELS] --------------------------------------------------------------------------

const DtcgSpace = Schema.Literals(Struct.keys(DTCG_TO_SPACE));
const Component = Schema.Union([Schema.Finite, Schema.Literal('none')]).pipe(
    Schema.decodeTo(Schema.NullOr(Schema.Finite), {
        decode: SchemaGetter.transform((value) => (value === 'none' ? null : value)),
        encode: SchemaGetter.transform((value) => value ?? 'none'),
    }),
);

class SwatchExtension extends Schema.Opaque<SwatchExtension>()(
    Schema.Struct({
        kind: Schema.optionalKey(Palette.Kind),
        device: Schema.optionalKey(Schema.Union([Palette.Value.cases.Cmyk, Palette.Value.cases.Gray])),
    }),
) {}

class DtcgToken extends Schema.Opaque<DtcgToken>()(
    Schema.Struct({
        $type: Schema.optionalKey(Schema.Literal('color')),
        $value: Schema.Struct({
            colorSpace: DtcgSpace,
            components: Schema.Tuple([Component, Component, Component]),
            alpha: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))),
            hex: Schema.optionalKey(Schema.String),
        }),
        $description: Schema.optionalKey(Schema.String),
        $extensions: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
    }),
) {}

const JsonDocument = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown));
const JsonDocumentPretty = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown), { space: 2 });

// --- [OPERATIONS] ----------------------------------------------------------------------

const codecFail = (detail: string, subject: string) => ColorError.of({ _tag: 'Codec', format: 'dtcg', detail }, subject);

const encodeColorValue = (color: Color) => {
    const dtcgSpace = SPACE_TO_DTCG.get(color.space);
    const exported = dtcgSpace === undefined ? color.to('srgb') : color;
    return {
        colorSpace: dtcgSpace ?? 'srgb',
        components: exported.coords.map((coord) => coord ?? 'none'),
        ...(exported.alpha === null || exported.alpha === 1 ? {} : { alpha: exported.alpha }),
        hex: exported.toHex({ collapse: false }),
    };
};

const encodeSwatch = (swatch: (typeof Palette.Swatch)['Type'], extensionKey?: string): Record.ReadonlyRecord<string, unknown> => {
    const encoded = Palette.Value.match(swatch.value, {
        Color: ({ color }) => ({ $value: encodeColorValue(color), device: undefined }),
        Cmyk: ({ c, m, y, k }) => ({
            $value: encodeColorValue(Color.of('srgb', [(1 - c) * (1 - k), (1 - m) * (1 - k), (1 - y) * (1 - k)])),
            device: { _tag: 'Cmyk' as const, c, m, y, k },
        }),
        Gray: ({ gray }) => ({
            $value: encodeColorValue(Color.of('srgb', [gray, gray, gray])),
            device: { _tag: 'Gray' as const, gray },
        }),
    });
    const extension: Record.ReadonlyRecord<string, unknown> = {
        ...(swatch.kind === 'process' ? {} : { kind: swatch.kind }),
        ...(encoded.device === undefined ? {} : { device: encoded.device }),
    };
    return {
        $type: 'color',
        $value: encoded.$value,
        ...(extensionKey !== undefined && Struct.keys(extension).length > 0 ? { $extensions: { [extensionKey]: extension } } : {}),
    };
};

const encodeSwatches = (swatches: readonly (typeof Palette.Swatch)['Type'][], extensionKey?: string) => Record.fromIterableWith(swatches, (swatch) => [swatch.name, encodeSwatch(swatch, extensionKey)]);

const encode = (palette: Palette, options?: { readonly pretty?: boolean; readonly extensionKey?: string }): Result.Result<string, ColorError> => {
    const root: Record<string, unknown> = {
        ...(palette.name === undefined ? {} : { $description: palette.name }),
        ...encodeSwatches(palette.swatches, options?.extensionKey),
        ...Record.fromIterableWith(palette.groups, (group) => [group.name, { $type: 'color', ...encodeSwatches(group.swatches, options?.extensionKey) }]),
    };
    return Schema.encodeResult(options?.pretty === false ? JsonDocument : JsonDocumentPretty)(root).pipe(Result.mapError(codecFail('failed to encode DTCG JSON', 'dtcg')));
};

const decodeSwatchToken = (name: string, raw: Record.ReadonlyRecord<string, unknown>, inheritedType: string | undefined, subject: string, extensionKey?: string): Result.Result<(typeof Palette.Swatch)['Type'], ColorError> =>
    Result.gen(function* () {
        const tokenType = Predicate.isString(raw['$type']) ? raw['$type'] : inheritedType;
        yield* Result.filterOrFail(Result.succeed(tokenType), (kind) => kind === 'color', codecFail(`token ${name} is not a color token`, subject));
        const token = yield* Schema.decodeUnknownResult(DtcgToken)(raw).pipe(Result.mapError(codecFail(`invalid DTCG color token ${name}`, subject)));
        const rawExt = extensionKey === undefined ? undefined : token.$extensions?.[extensionKey];
        const ext = rawExt === undefined ? undefined : yield* Schema.decodeUnknownResult(SwatchExtension)(rawExt).pipe(Result.mapError(codecFail(`invalid DTCG extension for ${name}`, subject)));
        const kind = ext?.kind ?? 'process';
        const value = ext?.device ?? { _tag: 'Color' as const, color: Color.of(DTCG_TO_SPACE[token.$value.colorSpace], token.$value.components, token.$value.alpha ?? 1) };
        return Palette.Swatch.make({ name, value, kind });
    });

const isStringRecord = Schema.is(Schema.Record(Schema.String, Schema.Unknown));

const collectGroupSwatches = (node: Record.ReadonlyRecord<string, unknown>, prefix: string, inheritedType: string | undefined, subject: string, extensionKey?: string): Result.Result<readonly (typeof Palette.Swatch)['Type'][], ColorError> => {
    const groupType = Predicate.isString(node['$type']) ? node['$type'] : inheritedType;
    const entries = Record.toEntries(node).filter(([key]) => !key.startsWith('$'));
    return Result.all(
        entries.map(([key, value]) =>
            Option.liftPredicate(value, isStringRecord).pipe(
                Option.match({
                    onNone: () => Result.fail(codecFail(`invalid DTCG entry ${key}`, subject)()),
                    onSome: (record) => {
                        const name = prefix.length === 0 ? key : `${prefix}.${key}`;
                        return Record.has(record, '$value') ? Result.map(decodeSwatchToken(name, record, groupType, subject, extensionKey), Array.of) : collectGroupSwatches(record, name, groupType, subject, extensionKey);
                    },
                }),
            ),
        ),
    ).pipe(Result.map((lists) => lists.flat()));
};

const decodeTopEntry = (key: string, value: unknown, rootType: string | undefined, subject: string, extensionKey?: string) =>
    Option.liftPredicate(value, isStringRecord).pipe(
        Option.match({
            onNone: () => Result.fail(codecFail(`invalid top-level entry ${key}`, subject)()),
            onSome: (record) =>
                Record.has(record, '$value')
                    ? Result.map(decodeSwatchToken(key, record, rootType, subject, extensionKey), (swatch) => ({ _tag: 'swatch' as const, swatch }))
                    : Result.map(collectGroupSwatches(record, '', rootType, subject, extensionKey), (swatches) => ({ _tag: 'group' as const, group: Palette.Group.make({ name: key, swatches }) })),
        }),
    );

const decode = (json: string, options?: { readonly subject?: string; readonly extensionKey?: string }): Result.Result<Palette, ColorError> => {
    const subject = options?.subject ?? 'dtcg';
    return Schema.decodeResult(JsonDocument)(json).pipe(
        Result.mapError(codecFail('invalid DTCG JSON document', subject)),
        Result.flatMap((doc) => {
            const rootType = Predicate.isString(doc['$type']) ? doc['$type'] : undefined;
            const name = Predicate.isString(doc['$description']) ? doc['$description'] : undefined;
            const entries = Record.toEntries(doc).filter(([key]) => !key.startsWith('$'));
            return Result.map(Result.all(entries.map(([key, value]) => decodeTopEntry(key, value, rootType, subject, options?.extensionKey))), (items) => {
                const [swatches, groups] = Array.partition(items, Filter.tagged('swatch'));
                return Palette.make({
                    ...(name === undefined ? {} : { name }),
                    groups: groups.map(Struct.get('group')),
                    swatches: swatches.map(Struct.get('swatch')),
                });
            });
        }),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Dtcg = {
    Space: DtcgSpace,
    encode,
    decode,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dtcg };
