import { Specifier } from '@rasm/object-model/specifier';
import type indesign from 'adobe:indesign';
import { Schema, Struct } from 'effect';
import { Collection } from '#/scripting/collection.shared';
import type { Fields } from '#/scripting/fields.shared';
import { Text } from '#/text/records.shared';

// --- [MODELS] --------------------------------------------------------------------------

class Extent extends Schema.Class<Extent, { readonly brand: unique symbol }>('Extent')(Struct.Record(['top', 'left', 'bottom', 'right'], Schema.Finite)) {}
class Layer extends Schema.TaggedClass<Layer, { readonly brand: unique symbol }>()('Layer', {
    index: Schema.Int,
    ...Struct.Record(['visible', 'locked', 'printable', 'ignoreWrap'] satisfies readonly (keyof indesign.Layer)[], Schema.Boolean),
    layerColor: Schema.Json,
    pageItems: Collection,
} satisfies Fields<indesign.Layer>) {}
class Link extends Schema.TaggedClass<Link, { readonly brand: unique symbol }>()('Link', {
    status: Schema.String,
    filePath: Schema.String,
    linkResourceURI: Schema.String,
    linkType: Schema.String,
    needed: Schema.Boolean,
    edited: Schema.Boolean,
    size: Schema.Finite,
    date: Schema.String,
    parent: Specifier.Reference,
} satisfies Fields<indesign.Link>) {}
class Page extends Schema.TaggedClass<Page, { readonly brand: unique symbol }>()('Page', {
    documentOffset: Schema.Int,
    side: Schema.String,
    extent: Extent,
    parent: Specifier.Reference,
    appliedMaster: Schema.OptionFromOptionalKey(Specifier.Reference),
    appliedSection: Specifier.Reference,
    marginPreferences: Schema.Struct({ top: Schema.Finite, bottom: Schema.Finite, left: Schema.Finite, right: Schema.Finite, columnsPositions: Schema.Array(Schema.Finite) } satisfies Fields<indesign.MarginPreference>),
    pageItems: Collection,
    masterPageItems: Collection.Count,
} satisfies Fields<indesign.Page, 'extent'>) {}
const spreadFields = {
    index: Schema.Int,
    showMasterItems: Schema.Boolean,
    appliedMaster: Schema.OptionFromOptionalKey(Specifier.Reference),
    pages: Schema.Array(Specifier.Reference.mapFields(Struct.assign(Struct.pick(Page.fields, ['side', 'extent'])))),
    pageItems: Collection,
} satisfies Fields<indesign.Spread | indesign.MasterSpread>;
class Spread extends Schema.TaggedClass<Spread, { readonly brand: unique symbol }>()('Spread', { ...spreadFields, allowPageShuffle: Schema.Boolean } satisfies Fields<indesign.Spread>) {}
class MasterSpread extends Schema.TaggedClass<MasterSpread, { readonly brand: unique symbol }>()('MasterSpread', { ...spreadFields, namePrefix: Schema.String, baseName: Schema.String } satisfies Fields<indesign.MasterSpread>) {}
class Document extends Schema.TaggedClass<Document, { readonly brand: unique symbol }>()('Document', {
    saved: Schema.Boolean,
    modified: Schema.Boolean,
    fullName: Schema.OptionFromOptionalKey(Schema.String),
    windows: Schema.Array(Specifier.Reference),
    documentPreferences: Schema.Struct({ intent: Schema.String, facingPages: Schema.Boolean, pageWidth: Schema.Finite, pageHeight: Schema.Finite } satisfies Fields<indesign.DocumentPreference>),
    viewPreferences: Schema.Struct({ horizontalMeasurementUnits: Schema.String, verticalMeasurementUnits: Schema.String, rulerOrigin: Schema.String } satisfies Fields<indesign.ViewPreference>),
    pages: Collection,
    spreads: Collection,
    masterSpreads: Schema.Array(Specifier.Reference.mapFields(Struct.assign({ pages: Collection } satisfies Fields<indesign.MasterSpread>))),
    sections: Schema.Array(Specifier.Reference.mapFields(Struct.assign({ pageStart: Specifier.Reference, length: Schema.Int, pageNumberStart: Schema.Int, continueNumbering: Schema.Boolean } satisfies Fields<indesign.Section>))),
    layers: Schema.Array(Specifier.Reference.mapFields(Struct.assign(Struct.pick(Layer.fields, ['visible', 'locked', 'printable'])))),
    stories: Collection,
    overset: Schema.Array(Schema.String),
    links: Schema.Record(Schema.String, Schema.Int),
    fonts: Schema.Array(Schema.Struct({ name: Schema.String, status: Schema.String } satisfies Fields<indesign.Font>)),
    swatches: Schema.Array(Specifier.Reference),
    placeGuns: Schema.Struct({ loaded: Schema.Boolean, pageItems: Collection } satisfies Fields<indesign.PlaceGun>),
    ...Struct.Record(['allParagraphStyles', 'allCharacterStyles', 'allObjectStyles', 'allTableStyles', 'allCellStyles'] satisfies readonly (keyof indesign.Document)[], Collection.Count),
    preflightOptions: Schema.Struct({
        ...Struct.Record(['preflightOff', 'preflightIncludeObjectsOnPasteboard', 'preflightIncludeNonprintingObjects'] satisfies readonly (keyof indesign.PreflightOption)[], Schema.Boolean),
        ...Struct.Record(['preflightProfilePolicy', 'preflightScope', 'preflightWhichLayers'] satisfies readonly (keyof indesign.PreflightOption)[], Schema.String),
        preflightWorkingProfile: Schema.Union([Schema.String, Specifier.Reference]),
    } satisfies Fields<indesign.PreflightOption>),
    activeProcess: Schema.OptionFromOptionalKey(Specifier.Reference),
    textDefaults: Schema.Struct(Text.ParagraphAttributes),
} satisfies Fields<indesign.Document, 'overset'>) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Document, Extent, Layer, Link, MasterSpread, Page, Spread };
