import { Declaration } from '@rasm/object-model/declaration';
import type { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { Array, Effect, Filter, Function, flow, Option, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

interface NodeEncoded {
    readonly name: string;
    readonly attributes: typeof Attributes.Encoded;
    readonly children: readonly (string | NodeEncoded)[];
}

const Flag = Schema.Literals(['true', 'false'])
    .transform([true, false])
    .pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(false)));
const Attributes = Schema.Struct({
    name: Schema.optionalKey(Schema.String),
    type: Schema.optionalKey(Schema.Literals(['class', 'instance', 'constructor', 'event'])),
    enumeration: Flag,
    optional: Flag,
    rwaccess: Schema.Literals(['readonly', 'readwrite'])
        .transform([true, false])
        .pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(false))),
});
class Node extends Schema.Opaque<Node>()(Schema.Struct({ name: Schema.String, attributes: Attributes, children: Schema.Array(Schema.Union([Schema.String, Schema.suspend((): Schema.Codec<Node, NodeEncoded> => Node)])) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDictionary = Schema.decodeUnknownEffect(Schema.Array(Node));

const elementsAt = (node: Node, ...path: readonly string[]) => path.reduce<IteratorObject<Node>>((nodes, name) => nodes.flatMap((current) => current.children.values().filter((child): child is Node => !Predicate.isString(child) && child.name === name)), [node].values());
const textOf = (node: Node): string => node.children.map((child) => (Predicate.isString(child) ? child : textOf(child))).join('');
const textAt = (node: Node, ...path: readonly string[]) =>
    Option.fromUndefinedOr(
        elementsAt(node, ...path)
            .map((child) => textOf(child).trim())
            .find(String.isNonEmpty),
    );
const decodeFinite = Schema.decodeOption(Schema.FiniteFromString);
const readTyped = (node: Node) => ({
    name: node.attributes.name ?? '',
    description: textAt(node, 'shortdesc'),
    type: Option.liftPredicate(
        Array.filterMap(
            elementsAt(node, 'datatype'),
            Filter.fromPredicateOption((datatype: Node) => Option.map(textAt(datatype, 'type'), (base) => (elementsAt(datatype, 'array').some(Function.constTrue) ? `${base}[]` : base))),
        ).join(' | '),
        String.isNonEmpty,
    ),
    minimum: Option.flatMap(textAt(node, 'datatype', 'min'), decodeFinite),
    maximum: Option.flatMap(textAt(node, 'datatype', 'max'), decodeFinite),
    optional: node.attributes.optional,
});
const ExtendScriptDeclarations = {
    core: { root: 'types-for-adobe/shared', lib: [], types: ['types-for-adobe/shared/global', 'types-for-adobe/shared/ScriptUI'] } satisfies Parameters<TypeScriptDeclarations['load']>[0],
    read: Effect.fn('ExtendScriptDeclarations.read')(function* (dictionary: string, core: Pick<ReturnType<typeof Declaration.catalog<typeof Declaration.cases.Class.Type, typeof Declaration.cases.Enumeration.Type>>, 'classes' | 'enumerations'>) {
        const nodes = yield* Stream.make(dictionary).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['dictionary', 'package', 'classdef'])), Stream.runCollect, Effect.flatMap(decodeDictionary));
        const constructors = nodes.some((node) => elementsAt(node, 'elements').some((group) => group.attributes.type === 'constructor'));
        const [enumerations, classes] = Record.partition(
            Record.fromIterableWith(nodes, (node) => {
                const name = node.attributes.name ?? '';
                const description = textAt(node, 'shortdesc');
                const groups = elementsAt(node, 'elements').toArray();
                return [
                    name,
                    node.attributes.enumeration
                        ? Declaration.cases.Enumeration.make({
                              name,
                              description,
                              members: elementsAt(node, 'elements', 'property')
                                  .map((property) => ({ name: property.attributes.name ?? '', description: textAt(property, 'shortdesc'), value: textAt(property, 'datatype', 'value') }))
                                  .toArray(),
                          })
                        : Declaration.cases.Class.make({
                              name,
                              description,
                              parents: Option.toArray(textAt(node, 'superclass')),
                              constructible: constructors ? groups.some((group) => group.attributes.type === 'constructor') : !groups.some((group) => group.attributes.type === 'instance'),
                              fields: groups
                                  .values()
                                  .flatMap((group) => elementsAt(group, 'property').map((property) => Declaration.Field.make({ ...readTyped(property), static: constructors && group.attributes.type === 'class', readonly: property.attributes.rwaccess })))
                                  .toArray(),
                              methods: groups
                                  .values()
                                  .filter((group) => group.attributes.type !== 'constructor')
                                  .flatMap((group) =>
                                      elementsAt(group, 'method').map((method) => Declaration.Method.make({ ...readTyped(method), static: constructors && group.attributes.type === 'class', parameters: elementsAt(method, 'parameters', 'parameter').map(flow(readTyped, Declaration.Parameter.make)).toArray() })),
                                  )
                                  .toArray(),
                          }),
                ];
            }),
            Filter.tagged('Enumeration'),
        );
        return Declaration.catalog<typeof Declaration.cases.Class.Type, typeof Declaration.cases.Enumeration.Type>(Struct.assign(core.classes, classes), Struct.assign(core.enumerations, enumerations));
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScriptDeclarations };
