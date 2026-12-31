import type { Face } from '@rasm/harfbuzz/face';
import { Feature } from '@rasm/harfbuzz/feature';
import { otTagsFromScriptAndLanguage } from '@rasm/harfbuzz/shape';
import { Array, Data, Option, Record, Struct } from 'effect';
import type { FontNames } from '#/font/names';
import { VARIANTS } from '#/style/variants';
import type { ShapedText } from '#/text/shaped-text';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULT_LANGUAGE = 0xff_ff;
const TABLES = ['GSUB', 'GPOS'] as const;

const CHOOSABLE = /^(?:aalt|salt|cv\d{2})$/v;
const STYLISTIC = /^ss\d{2}$/v;

const MUTUALLY_EXCLUSIVE = new Map(
    Record.values({ ...VARIANTS.keywords, ...VARIANTS.numeric, ...VARIANTS.eastAsian }).flatMap((group: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, number>>) => {
        const choices = Record.values(group).map(Struct.keys);
        const tags = new Set(choices.flat());
        return Array.fromIterable(tags).map((tag) => [tag, tags.difference(new Set(choices.filter((choice) => choice.includes(tag)).flat()))] as const);
    }),
);

// --- [TYPES] ---------------------------------------------------------------------------

class FontLayout extends Data.Class<{ readonly handle: Face; readonly names: FontNames }> {
    static readonly justificationAlternates = 'jalt';

    readonly #records = Map.groupBy(
        TABLES.flatMap((table) => this.handle.getTableFeatureTags(table).map((tag, index) => ({ table, tag, index }))),
        Struct.get('tag'),
    );

    readonly #settings = this.handle.aatFeatures().flatMap((feature) => feature.selectors.flatMap((selector) => selector.featureTags.map((tag) => ({ tag, exclusive: feature.defaultIndex !== undefined, type: feature.type, enable: selector.enable }))));
    readonly #coverage = new Map<string, ReadonlySet<number>>();
    readonly #lookups = { GSUB: new Map<string, readonly number[]>(), GPOS: new Map<string, readonly number[]>() };

    readonly tags: ReadonlySet<string> = new Set([...this.#records.keys(), ...this.#settings.map(Struct.get('tag'))]);

    readonly languageSystems = TABLES.flatMap((table) => this.handle.getTableScriptTags(table).map((script, scriptIndex) => ({ table, script, scriptIndex }))).flatMap(({ table, script, scriptIndex }) =>
        [[Option.none<string>(), DEFAULT_LANGUAGE] as const, ...this.handle.getScriptLanguageTags(table, scriptIndex).map((language, index) => [Option.some(language), index] as const)].map(([language, index]) => ({ table, script, language, features: this.handle.getLanguageFeatureTags(table, scriptIndex, index) })),
    );

    features() {
        return Array.fromIterable(this.tags).map((tag) => {
            const featureNames = Array.findFirst(this.#records.get(tag) ?? [], (record) => Option.map(Option.fromUndefinedOr(this.handle.getFeatureNameIds(record.table, record.index)), (ids) => ({ ...record, ids })));
            return {
                tag,
                ...Record.map({ name: 'uiLabelNameId', tooltip: 'uiTooltipTextNameId', sample: 'sampleTextNameId' } as const, (key) => Option.flatMap(featureNames, ({ ids }) => this.names.findById(ids[key]))),
                parameters: Option.toArray(featureNames).flatMap(({ ids }) => ids.paramUiLabelNameIds.flatMap((id) => Option.toArray(this.names.findById(id)))),
                characters: Option.toArray(featureNames).flatMap(({ table, index }) => Array.fromIterable(this.handle.featureCharacters(table, index)).map((point) => String.fromCodePoint(point))),
                mutuallyExclusive: this.mutuallyExclusive(tag),
            };
        });
    }

    mutuallyExclusive(tag: string): readonly string[] {
        const opposed = new Set(this.#settings.filter((own) => own.tag === tag && own.exclusive).flatMap((own) => this.#settings.filter((other) => other.type === own.type && other.enable !== own.enable).map(Struct.get('tag'))));
        return Array.fromIterable(this.tags.has(tag) ? this.tags : []).filter((other) => other !== tag && (MUTUALLY_EXCLUSIVE.get(tag)?.has(other) === true || opposed.has(other) || (STYLISTIC.test(tag) && STYLISTIC.test(other) && !this.coverage(tag).isDisjointFrom(this.coverage(other)))));
    }

    unsetMutuallyExclusive(features: Record.ReadonlyRecord<string, number | null>): Record.ReadonlyRecord<string, number | null> {
        const unset = Record.toEntries(features).flatMap(([tag, value]) => (value !== null && value > 0 ? this.mutuallyExclusive(tag) : []));
        return { ...Record.fromIterableWith(unset, (tag) => [tag, null]), ...features };
    }

    lookups(table: (typeof TABLES)[number], tag: string) {
        return this.#lookups[table].getOrInsertComputed(tag, () => Array.dedupe((this.#records.get(tag) ?? []).flatMap((record) => (record.table === table ? this.handle.getFeatureLookups(table, record.index) : []))));
    }

    coverage(tag: string) {
        return this.#coverage.getOrInsertComputed(tag, () => new Set(this.lookups('GSUB', tag).flatMap((lookup) => Array.fromIterable(this.handle.lookupGlyphs('GSUB', lookup).input))));
    }

    alternates(tag: string, glyph: number): readonly number[] {
        const lookups = this.coverage(tag).has(glyph) ? this.lookups('GSUB', tag) : [];
        return lookups.map((lookup) => Array.fromIterable(this.handle.glyphAlternates(lookup, glyph))).find(Array.isArrayNonEmpty) ?? [];
    }

    choices({ glyphs }: Pick<ShapedText, 'glyphs'>) {
        const choosable = Array.fromIterable(this.tags).filter((tag) => CHOOSABLE.test(tag));
        return Array.cartesian(glyphs, choosable).flatMap(([{ glyph, cluster }, tag]) => this.alternates(tag, glyph).map((alternate, index) => ({ cluster, glyph: alternate, feature: new Feature(tag, index + 1, cluster, cluster + 1) })));
    }

    supports(tag: string, script: string) {
        const selected = this.handle.selectTableScript('GSUB', otTagsFromScriptAndLanguage(script, '').scriptTags);
        return selected === undefined ? this.languageSystems.every(({ table }) => table !== 'GSUB') && this.tags.has(tag) : this.handle.getLanguageFeatureTags('GSUB', selected.index, DEFAULT_LANGUAGE).includes(tag);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontLayout };
