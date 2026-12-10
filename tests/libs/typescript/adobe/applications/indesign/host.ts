import { RequestPayloads } from '@rasm/indesign/requests/payloads';
import { InDesign } from '@rasm/indesign/scripting/application';
import fs from 'adobe:fs';
import type { InDesignDOMObject } from 'adobe:indesign';
import uxp from 'adobe:uxp';
import { Effect, Option, Predicate, type Record, Schema } from 'effect';
import { vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const enumerations = vi.hoisted(() => ({
    NothingEnum: ['NOTHING'],
    ScriptLanguage: ['UXPSCRIPT', 'JAVASCRIPT'],
    UndoModes: ['ENTIRE_SCRIPT'],
    UserInteractionLevels: ['NEVER_INTERACT', 'INTERACT_WITH_ALL'],
    SaveOptions: ['NO'],
    DigitsTypeOptions: ['DEFAULT_DIGITS', 'NATIVE_DIGITS', 'ARABIC_DIGITS', 'HINDI_DIGITS', 'FARSI_DIGITS', 'FULL_FARSI_DIGITS'],
    Justification: ['LEFT_ALIGN', 'RIGHT_ALIGN', 'CENTER_ALIGN', 'TO_BINDING_SIDE', 'AWAY_FROM_BINDING_SIDE', 'LEFT_JUSTIFIED', 'RIGHT_JUSTIFIED', 'CENTER_JUSTIFIED', 'FULLY_JUSTIFIED'],
    ParagraphDirectionOptions: ['LEFT_TO_RIGHT_DIRECTION', 'RIGHT_TO_LEFT_DIRECTION'],
    ParagraphJustificationOptions: ['DEFAULT_JUSTIFICATION', 'ARABIC_JUSTIFICATION', 'NASKH_JUSTIFICATION', 'NASKH_KASHIDA_JUSTIFICATION', 'NASKH_TATWEEL_JUSTIFICATION', 'NASKH_TATWEEL_JUSTIFICATION_FRAC', 'NASKH_KASHIDA_JUSTIFICATION_FRAC'],
    SingleWordJustification: ['LEFT_ALIGN', 'RIGHT_ALIGN', 'CENTER_ALIGN', 'FULLY_JUSTIFIED'],
    PNGColorSpaceEnum: ['RGB'],
    PNGQualityEnum: ['MAXIMUM'],
    PNGExportRangeEnum: ['EXPORT_RANGE'],
    ExportFormat: ['PNG_FORMAT'],
}));
vi.mock('adobe:indesign', async () => {
    const effect = await import('effect');
    class Enumerator {
        readonly owner: string;
        readonly name: string;
        constructor(owner: string, name: string) {
            this.owner = owner;
            this.name = name;
        }
        equals(other: unknown): boolean {
            return other instanceof Enumerator && other.owner === this.owner && other.name === this.name;
        }
        toString() {
            return this.name;
        }
    }
    return {
        default: {
            Enumerator,
            ...effect.Record.map(enumerations, (names, kind) => effect.Record.fromIterableWith(names, (name) => [name, new Enumerator(kind, name)])),
        },
    };
});
vi.mock('../../../../../../libs/typescript/adobe/applications/indesign/scripting/model.node.ts', async () => {
    const effect = await import('effect');
    const fields: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, { readonly classes?: readonly string[]; readonly collection?: string }>> = {
        Text: { digitsType: { classes: ['DigitsTypeOptions'] }, paragraphJustification: { classes: ['ParagraphJustificationOptions'] }, kashidas: {}, paragraphKashidaWidth: {}, justification: { classes: ['Justification'] } },
        Document: { pages: { collection: 'Page' }, modified: {}, page: {} },
        Page: { name: {} },
        FindChangeDropShadowSetting: { opacity: {}, angle: {}, properties: {} },
        FindTextPreference: { findWhat: {} },
        ChangeTextPreference: { changeTo: {} },
        FindChangeTextOption: { caseSensitive: {} },
    };
    return {
        readModel: () => effect.Schema.encodeSync(effect.Schema.fromJsonString(effect.Schema.Unknown))({ classes: effect.Record.map(fields, (each) => ({ fields: effect.Record.map(each, (field) => ({ settable: true, classes: [], ...field })), methods: {} })), enumerations }),
    };
});
vi.mock('adobe:uxp', () => ({ default: {} }));
vi.mock('adobe:fs', () => ({
    default: {
        readFileSync: (file: string): unknown => {
            const module: unknown = globalThis.require('fs');
            const read = Option.liftPredicate(Predicate.hasProperty(module, 'readFileSync') ? module.readFileSync : undefined, Predicate.isFunction).pipe(Option.getOrThrowWith(() => new TypeError('missing scoped host file operation')));
            return Reflect.apply(read, module, [file]);
        },
    },
}));

// --- [OPERATIONS] ----------------------------------------------------------------------

const dom = <T extends object>(kind: string, specifier: string, properties: T) => Object.assign(properties, { constructorName: kind, toSpecifier: () => specifier, isValid: Predicate.hasProperty(properties, 'isValid') && Predicate.isBoolean(properties.isValid) ? properties.isValid : true });
const object = (kind: string, specifier: string, properties: object): InDesignDOMObject<unknown> => Option.liftPredicate(dom(kind, specifier, properties), InDesign.domObject).pipe(Option.getOrThrowWith(() => new TypeError('invalid DOM fixture')));
const collection = <T>(items: readonly T[]) => ({
    length: items.length,
    everyItem: () => ({ getElements: () => [...items] }),
    item: (index: number) => items[index],
});
const hosted = <A, E, R>(effect: Effect.Effect<A, E, R>, app: object = {}) =>
    Effect.flatMap(InDesign.make, (host) =>
        Effect.provideService(
            effect,
            InDesign,
            Object.assign(host, {
                app: Object.defineProperties(
                    { scriptPreferences: { userInteractionLevel: host.UserInteractionLevels.INTERACT_WITH_ALL }, documents: { everyItem: () => ({ id: [] }) }, translateKeyString: () => 'Manual', doScript: (body: unknown): unknown => (Predicate.isFunction(body) ? Reflect.apply(body, undefined, []) : undefined) },
                    Object.getOwnPropertyDescriptors(app),
                ),
            }),
        ),
    );

const hostModules = { uxp, fs };
const requested = (target: string): RequestPayloads['Change']['target'] => Schema.decodeSync(RequestPayloads.Change)({ target, values: {} }).target;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Host = { collection, dom, hosted, hostModules, object, requested } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
