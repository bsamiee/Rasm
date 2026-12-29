import { ColorSpace, spaces } from 'colorjs.io/fn';
import { Array, Effect, JsonPointer, Match, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, SchemaTransformation, String } from 'effect';
import { Color } from '#/color';
import { Palette } from '#/theme/palette';

// --- [VALUES] --------------------------------------------------------------------------

const SPACES = Record.fromIterableBy([spaces.sRGB, spaces.sRGB_Linear, spaces.HSL, spaces.HWB, spaces.Lab, spaces.LCH, spaces.OKLab, spaces.OKLCH, spaces.P3, spaces.A98RGB, spaces.ProPhoto, spaces.REC_2020, spaces.XYZ_D65, spaces.XYZ_D50], ({ cssId }) => cssId);

const { kind: Kind, value: Ink } = Palette.Swatch.fields;

// --- [TYPES] ---------------------------------------------------------------------------

type Definition = { readonly content: unknown; readonly type: string | undefined; readonly references: readonly string[] };

type Resolution<A> = Result.Result<A, SchemaIssue.Issue>;

type Node = { readonly document: unknown; readonly definitions: Array.NonEmptyReadonlyArray<Definition>; readonly inValue: boolean };

const Component = Schema.Union([Schema.Finite, Schema.Literal('none')]).pipe(Schema.decodeTo(Schema.NullOr(Schema.Finite), SchemaTransformation.transform({ decode: (component) => (component === 'none' ? null : component), encode: (coord) => coord ?? 'none' })));

const Space = Schema.String.pipe(
    Schema.decodeTo(Schema.instanceOf(ColorSpace), { decode: SchemaGetter.transformEffect((id) => Effect.fromOption(Record.get(SPACES, id)).pipe(Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: Record.keys(SPACES).join(', ') })))), encode: SchemaGetter.transform((space) => space.cssId) }),
);

const Value = Schema.Struct({ colorSpace: Space, components: Schema.Tuple([Component, Component, Component]), alpha: Schema.optionalKey(Color.UnitInterval), hex: Schema.optionalKey(Schema.Unknown) }).pipe(
    Schema.decodeTo(
        Schema.toType(Color),
        SchemaTransformation.transform({
            decode: ({ colorSpace, components, alpha }) => Color.of(colorSpace, components, alpha),
            encode: (color) => {
                const target = Array.findFirst([color.space, spaces.sRGB], (space) => Record.has(SPACES, space.cssId) && color.inGamut(space)).pipe(Option.getOrElse(() => spaces.OKLCH));
                const { space, coords, alpha } = color.to(target);
                return { colorSpace: space, components: coords, ...(alpha !== 1 && { alpha: alpha ?? 0 }), hex: color.withAlpha(1).toHex() };
            },
        }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFERENCES]

const decodeAlias = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['{', Schema.String, '}']));

const refuse = (expected: string) => new SchemaIssue.InvalidValue({ expected });

const has = (value: unknown, key: string): value is Readonly<Record<string, unknown>> => Predicate.isObjectOrArray(value) && Object.hasOwn(value, key);

const openRoot = (document: unknown, references: readonly string[] = []): Resolution<Node> => Result.map(open(document, { content: document, type: undefined, references }, false), (definitions) => ({ document, definitions, inValue: false }));

const step = ({ document, definitions, inValue: isInside }: Node, key: string): Resolution<Node> => {
    const inValue = isInside || key === '$value';
    const isGroup = ({ content }: Definition) => !inValue && Predicate.isReadonlyObject(content) && !has(content, '$value');
    const candidates = definitions.flatMap(({ content, type, references }) => (has(content, key) ? [{ content: content[key], type, references }] : []));
    return Array.match(candidates[0] !== undefined && isGroup(candidates[0]) ? Array.takeWhile(candidates, isGroup) : candidates.slice(0, 1), {
        onEmpty: () => Result.fail(refuse(`${key}, which a reference names`)),
        onNonEmpty: (merged) => Result.map(Result.all(Array.map(merged, (definition) => open(document, definition, inValue))), (nodes) => ({ document, definitions: Array.flatten(nodes), inValue })),
    });
};

const open = (document: unknown, { content, type: inherited, references }: Definition, inValue: boolean): Resolution<Node['definitions']> => {
    const { $extends, $ref = $extends, ...ownMembers } = Predicate.isReadonlyObject(content) ? content : { $ref: inValue ? Option.map(decodeAlias(content), ([, path]) => `{${path}.$value}`).pipe(Option.getOrUndefined) : undefined };
    const type = Predicate.isString(ownMembers['$type']) ? ownMembers['$type'] : undefined;
    return $ref === undefined
        ? Result.succeed([{ content, type: type ?? inherited, references }])
        : Result.gen(function* () {
              const reference = yield* Result.liftPredicate($ref, Predicate.isString, () => refuse('reference in braces or as a JSON pointer'));
              yield* Result.liftPredicate(
                  references,
                  (earlier) => !earlier.includes(reference),
                  () => refuse('reference that does not lead back to itself'),
              );
              const path = yield* Option.match(decodeAlias(reference), {
                  onNone: () => Result.fromNullishOr(JsonPointer.parseUriFragment(reference) ?? JsonPointer.parseUriFragment(encodeURI(reference.toWellFormed())), () => refuse('reference in braces or as a JSON pointer')),
                  onSome: ([, dotted]) => Result.succeed(dotted.split('.')),
              });
              const target = yield* Array.reduce(path, openRoot(document, [...references, reference]), (node, key) => Result.flatMap(node, (parent) => step(parent, key)));
              const isToken = target.inValue && !inValue;
              const local = isToken ? { ...ownMembers, $value: { $ref: reference } } : ownMembers;
              return Record.isEmptyRecord(local) ? target.definitions : [{ content: local, type: type ?? target.definitions[0].type ?? inherited, references }, ...(isToken ? [] : target.definitions)];
          });
};

// --- [TOKENS]

const tokenOf = (extension: string | undefined) => {
    const token = Schema.Struct({
        $type: Schema.Literal('color'),
        $value: Value,
        $extensions: Schema.optionalKey(Schema.Struct(Record.fromIterableWith(Array.fromNullishOr(extension), (vendor) => [vendor, Schema.optionalKey(Schema.Struct({ kind: Schema.optionalKey(Kind.schema), device: Schema.optionalKey(Schema.Union([Ink.cases.Cmyk, Ink.cases.Gray])) }))]))),
    }).pipe(
        Schema.decodeTo(
            Schema.toType(Schema.Struct({ value: Ink, kind: Kind.schema })),
            SchemaTransformation.transform({
                decode: ({ $value: color, $extensions = {} }) => {
                    const { kind = 'process', device = Ink.cases.Color.make({ color }) } = $extensions[extension ?? ''] ?? {};
                    return { value: device, kind };
                },
                encode: ({ value, kind }) => ({
                    $type: 'color' as const,
                    $value: Ink.match(value, { Color: ({ color }) => color, Cmyk: ({ c, m, y, k }) => Color.of(spaces.sRGB, [(1 - c) * (1 - k), (1 - m) * (1 - k), (1 - y) * (1 - k)]), Gray: ({ gray }) => Color.of(spaces.sRGB, [gray, gray, gray]) }),
                    ...(extension !== undefined && { $extensions: { [extension]: { kind, ...(!Ink.guards.Color(value) && { device: value }) } } }),
                }),
            }),
        ),
    );
    return { decode: Schema.decodeUnknownResult(token), encode: Schema.encodeSync(token) };
};

const members = ({ definitions }: Node) => Array.dedupe(definitions.flatMap(({ content }) => (Predicate.isReadonlyObject(content) ? Record.keys(content) : [])));

const resolveValue = (node: Node): Resolution<unknown> => {
    const member = (key: string) => Result.flatMap(step(node, key), resolveValue);
    return Match.value(node.definitions[0].content).pipe(
        Match.when(
            (value: unknown) => Array.isArray(value),
            (items) => Result.all(items.map((_, index) => member(`${index}`))),
        ),
        Match.when(Predicate.isReadonlyObject, () => Result.all(Record.fromIterableWith(members(node), (key) => [key, member(key)]))),
        Match.orElse(Result.succeed),
    );
};

const colorsOf = (node: Node, token: ReturnType<typeof tokenOf>) =>
    Result.gen(function* () {
        const [{ content }] = node.definitions;
        const value = yield* step(node, '$value');
        const type = yield* Result.liftPredicate(has(content, '$type') ? content['$type'] : value.definitions[0].type, Predicate.isString, () => refuse('type, of its own, its reference or its group'));
        return type === 'color' ? [yield* Result.mapError(token.decode({ $type: type, $value: yield* resolveValue(value), ...(has(content, '$extensions') && { $extensions: content['$extensions'] }) }), ({ issue }) => issue)] : [];
    });

const read = (parent: Node, key: string, path: readonly string[], token: ReturnType<typeof tokenOf>): Resolution<{ readonly key: string; readonly type: string | undefined; readonly isToken: boolean; readonly isEmpty: boolean; readonly swatches: Palette['swatches'] }> =>
    Result.gen(function* () {
        const node = yield* step(parent, key);
        const isToken = node.definitions.some(({ content }) => has(content, '$value'));
        const children = members(node).filter((member) => member === '$root' || !member.startsWith('$'));
        yield* Result.liftPredicate(
            node,
            ({ definitions }) => definitions.every(({ content }) => Predicate.isReadonlyObject(content)) && !(isToken && Array.isArrayNonEmpty(children)),
            () => refuse('token or a group, not both'),
        );
        const ownColors = isToken ? yield* colorsOf(node, token) : [];
        const nested = yield* Result.all(children.map((child) => read(node, child, [...path, child], token)));
        return { key, type: node.definitions[0].type, isToken, isEmpty: Array.isArrayEmpty(children), swatches: [...ownColors.map((swatch) => ({ ...swatch, name: (key === '$root' ? path.slice(0, -1) : path).join('.') })), ...nested.flatMap(({ swatches }) => swatches)] };
    }).pipe(Result.mapError((issue) => new SchemaIssue.Pointer([key], issue)));

const nest = (entries: readonly (readonly [path: readonly string[], token: unknown])[]): Record.ReadonlyRecord<string, unknown> =>
    Record.map(
        Array.groupBy(entries, ([[head = '$root']]) => head),
        ([[path, token], ...others]) => (path.length < 2 && Array.isArrayEmpty(others) ? token : nest([[path.slice(1), token], ...others.map(([[, ...rest], other]) => [rest, other] as const)])),
    );

const Dtcg = ({ extension, indent }: { readonly extension?: string | undefined; readonly indent?: number | undefined } = {}) => {
    const token = tokenOf(extension);
    return Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown), { space: indent }).pipe(
        Schema.decodeTo(
            Schema.toType(Palette),
            SchemaTransformation.transformEffect({
                decode: (document) =>
                    openRoot(document).pipe(
                        Result.flatMap((root) =>
                            Result.all(
                                members(root)
                                    .filter((key) => !key.startsWith('$'))
                                    .map((key) => read(root, key, [], token)),
                            ),
                        ),
                        Result.map((entries) => {
                            const [tokens, groups] = Array.partition(entries, (entry) => (entry.isToken ? Result.succeed(entry) : Result.fail(entry)));
                            return Palette.make({
                                ...(Predicate.isString(document['$description']) && { name: document['$description'] }),
                                swatches: tokens.flatMap(({ key, swatches }) => swatches.map((swatch) => ({ ...swatch, name: key }))),
                                groups: groups.filter(({ type, isEmpty, swatches }) => type === 'color' || (isEmpty && type === undefined) || Array.isReadonlyArrayNonEmpty(swatches)).map(({ key, swatches }) => ({ name: key, swatches })),
                            });
                        }),
                        Effect.fromResult,
                    ),
                encode: ({ name, swatches, groups }) => {
                    const outer = [...swatches, ...groups].map((entry) => [entry.name]);
                    const inner = groups.map((group) => group.swatches.map((swatch) => (String.isEmpty(swatch.name) ? [] : swatch.name.split('.'))));
                    const tokens = (paths: readonly (readonly string[])[], colors: Palette['swatches']) => nest(Array.zipWith(paths, colors, (path, swatch) => [path, token.encode(swatch)] as const));
                    const refusedNames = [outer, ...inner].flatMap((paths) => [
                        ...paths.flat().filter((segment) => !/^(?!\$)[^.\{\}]+$/v.test(segment)),
                        ...Map.groupBy(paths, (path) => path.join('.'))
                            .entries()
                            .flatMap(([repeated, { length }]) => (length > 1 ? [repeated] : [])),
                    ]);
                    return Array.match(refusedNames, {
                        onEmpty: () => Effect.succeed({ ...(name !== undefined && { $description: name }), ...tokens(outer, swatches), ...Record.fromEntries(Array.zipWith(groups, inner, (group, paths) => [group.name, { $type: 'color', ...tokens(paths, group.swatches) }] as const)) }),
                        onNonEmpty: ([first]) => Effect.fail(new SchemaIssue.Pointer([first], refuse('name of its own without braces, a leading $ or, outside a group, a dot'))),
                    });
                },
            }),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dtcg };
