import { Declaration } from '@rasm/object-model/declaration';
import { DeclarationCatalog } from '@rasm/object-model/declaration-catalog';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { Array, Effect, flow, Option, Schema, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [OPERATIONS] ----------------------------------------------------------------------

const elementsAt = (element: Xml.Element, ...path: readonly string[]) => path.reduce<readonly Xml.Element[]>((elements, name) => elements.flatMap((parent) => Xml.children(parent, name)), [element]);

const textAt = (element: Xml.Element, ...path: readonly string[]) =>
    Array.findFirst(
        elementsAt(element, ...path).map((each) => Xml.text(each).trim()),
        String.isNonEmpty,
    );

const readNamed = (element: Xml.Element) => ({ name: element.attributes['name'] ?? '', description: textAt(element, 'shortdesc') });

const decodeFinite = Schema.decodeOption(Schema.FiniteFromString);

const readTyped = (element: Xml.Element) => ({
    ...readNamed(element),
    type: Option.liftPredicate(Array.getSomes(elementsAt(element, 'datatype').map((datatype) => Option.map(textAt(datatype, 'type'), (name) => `${name}${'[]'.repeat(elementsAt(datatype, 'array').length)}`))).join(' | '), String.isNonEmpty),
    minimum: Option.flatMap(textAt(element, 'datatype', 'min'), decodeFinite),
    maximum: Option.flatMap(textAt(element, 'datatype', 'max'), decodeFinite),
    optional: element.attributes['optional'] === 'true',
});

const extendScriptDeclarations = Effect.fn('extendScriptDeclarations')(function* (dictionary: string, { core = { root: 'types-for-adobe/shared', lib: [], types: ['types-for-adobe/shared/global', 'types-for-adobe/shared/ScriptUI'] } }: { readonly core?: typeof TypeScriptDeclarations.Sources.Type | undefined } = {}) {
    const coreCatalog = yield* TypeScriptDeclarations.use(({ load }) => load(core));
    const root = yield* Effect.fromResult(Xml.parse(dictionary, { maxElementSize: Infinity }));
    const definitions = elementsAt(root, 'package', 'classdef');
    const hasGroup = (definition: Xml.Element, type: string) => elementsAt(definition, 'elements').some(({ attributes }) => attributes['type'] === type);
    const constructors = definitions.some((definition) => hasGroup(definition, 'constructor'));
    const readMembers = (definition: Xml.Element, name: string) =>
        elementsAt(definition, 'elements')
            .filter(({ attributes }) => attributes['type'] !== 'constructor')
            .flatMap((group) => Xml.children(group, name).map((member) => ({ member, ...readTyped(member), static: constructors && group.attributes['type'] === 'class' })));
    const applicationCatalog = DeclarationCatalog.of(
        definitions.map((definition) =>
            definition.attributes['enumeration'] === 'true'
                ? Declaration.cases.Enumeration.make({ ...readNamed(definition), members: elementsAt(definition, 'elements', 'property').map((property) => ({ ...readNamed(property), value: textAt(property, 'datatype', 'value') })) })
                : Declaration.cases.Class.make({
                      ...readNamed(definition),
                      parents: Option.toArray(textAt(definition, 'superclass')),
                      constructible: constructors ? hasGroup(definition, 'constructor') : !hasGroup(definition, 'instance'),
                      fields: readMembers(definition, 'property').map(({ member, ...field }) => Declaration.Field.make({ ...field, readonly: member.attributes['rwaccess'] === 'readonly' })),
                      methods: readMembers(definition, 'method').map(({ member, ...method }) => Declaration.Method.make({ ...method, parameters: elementsAt(member, 'parameters', 'parameter').map(flow(readTyped, Declaration.Parameter.make)) })),
                  }),
        ),
    );
    return new DeclarationCatalog(() => {
        const coreDeclarations = coreCatalog.read();
        const applicationDeclarations = applicationCatalog.read();
        return { classes: Struct.assign(coreDeclarations.classes, applicationDeclarations.classes), enumerations: Struct.assign(coreDeclarations.enumerations, applicationDeclarations.enumerations) };
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { extendScriptDeclarations };
