import { Specifier } from '@rasm/object-model/specifier';
import type indesign from 'adobe:indesign';
import { Schema } from 'effect';
import type { Fields } from '#/scripting/records.shared';
import { ParagraphAttributes } from '#/text/records.shared';

// --- [MODELS] --------------------------------------------------------------------------

const styleFields = {
    group: Schema.Array(Schema.String),
    basedOn: Schema.Array(Specifier.Reference),
    differing: Schema.JsonObject,
} satisfies Fields<indesign.ParagraphStyle | indesign.CharacterStyle | indesign.ObjectStyle | indesign.TableStyle | indesign.CellStyle, 'group' | 'differing'>;
class ParagraphStyle extends Schema.TaggedClass<ParagraphStyle, { readonly brand: unique symbol }>()('ParagraphStyle', { ...styleFields, nextStyle: Specifier.Reference, ...ParagraphAttributes } satisfies Fields<indesign.ParagraphStyle, 'group' | 'differing'>) {}
class CharacterStyle extends Schema.TaggedClass<CharacterStyle, { readonly brand: unique symbol }>()('CharacterStyle', styleFields) {}
class ObjectStyle extends Schema.TaggedClass<ObjectStyle, { readonly brand: unique symbol }>()('ObjectStyle', styleFields) {}
class TableStyle extends Schema.TaggedClass<TableStyle, { readonly brand: unique symbol }>()('TableStyle', styleFields) {}
class CellStyle extends Schema.TaggedClass<CellStyle, { readonly brand: unique symbol }>()('CellStyle', styleFields) {}
const Style = Schema.Union([ParagraphStyle, CharacterStyle, ObjectStyle, TableStyle, CellStyle]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CellStyle, CharacterStyle, ObjectStyle, ParagraphStyle, Style, TableStyle };
