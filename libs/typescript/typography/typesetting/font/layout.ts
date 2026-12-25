import type { Face } from '@rasm/harfbuzz/face';
import { Feature } from '@rasm/harfbuzz/feature';
import { otTagsFromScriptAndLanguage } from '@rasm/harfbuzz/shape';
import { Array, Data, Option, Record, Struct } from 'effect';
import type { FontNames } from '#/font/names';
import type { ShapedText } from '#/text/shaped-text';

// --- [VALUES] --------------------------------------------------------------------------

const TABLES = ['GSUB', 'GPOS'] as const;
const DEFAULT_LANGUAGE = 0xff_ff;
const CHOOSABLE = /^(?:aalt|salt|cv\d{2})$/v;
const STYLISTIC = /^ss\d{2}$/v;
const EXCLUSIVE: readonly (readonly (readonly string[])[])[] = [
    [['lnum'], ['onum']],
    [['pnum'], ['tnum']],
    [['frac'], ['afrc']],
    [['subs'], ['sups']],
    [['smcp'], ['c2sc', 'smcp'], ['pcap'], ['c2pc', 'pcap'], ['unic'], ['titl']],
    [['jp78'], ['jp83'], ['jp90'], ['jp04'], ['smpl'], ['trad']],
    [['fwid'], ['pwid']],
];
const MUTUALLY_EXCLUSIVE = new Map(EXCLUSIVE.flatMap((values) => values.flat().map((tag) => [tag, new Set(values.flat()).difference(new Set(values.filter((value) => value.includes(tag)).flat()))] as const)));

// --- [TYPES] ---------------------------------------------------------------------------

class FontLayout extends Data.Class<{ readonly handle: Face; readonly names: FontNames }> {
    static readonly justificationAlternates = 'jalt';

    readonly #records = TABLES.flatMap((table) => this.handle.getTableFeatureTags(table).map((tag, at) => ({ table, tag, at })));
    readonly #settings = this.handle.aatFeatures().flatMap((feature) => feature.selectors.flatMap((selector) => selector.featureTags.map((tag) => ({ tag, exclusive: feature.defaultIndex !== undefined, type: feature.type, enable: selector.enable }))));
    readonly #lookups = { GSUB: new Map<string, readonly number[]>(), GPOS: new Map<string, readonly number[]>() };
    readonly #coverage = new Map<string, ReadonlySet<number>>();
    readonly tags: ReadonlySet<string> = new Set([...this.#records, ...this.#settings].map(Struct.get('tag')));
    readonly languageSystems = TABLES.flatMap((table) => this.handle.getTableScriptTags(table).map((script, at) => ({ table, script, at }))).flatMap(({ table, script, at }) =>
        [[Option.none<string>(), DEFAULT_LANGUAGE] as const, ...this.handle.getScriptLanguageTags(table, at).map((language, index) => [Option.some(language), index] as const)].map(([language, index]) => ({ table, script, language, features: this.handle.getLanguageFeatureTags(table, at, index) })),
    );

    features() {
        return Array.fromIterable(this.tags).map((tag) => {
            const named = Array.findFirst(
                this.#records.filter((record) => record.tag === tag),
                (record) => Option.map(Option.fromUndefinedOr(this.handle.getFeatureNameIds(record.table, record.at)), (ids) => ({ ...record, ids })),
            );
            return {
                tag,
                ...Record.map({ name: 'uiLabelNameId', tooltip: 'uiTooltipTextNameId', sample: 'sampleTextNameId' } as const, (key) => Option.flatMap(named, ({ ids }) => this.names.findById(ids[key]))),
                parameters: Option.toArray(named).flatMap(({ ids }) => ids.paramUiLabelNameIds.flatMap((id) => Option.toArray(this.names.findById(id)))),
                characters: Option.toArray(named).flatMap(({ table, at }) => Array.fromIterable(this.handle.featureCharacters(table, at)).map((point) => String.fromCodePoint(point))),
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
        return this.#lookups[table].getOrInsertComputed(tag, () => Array.dedupe(this.#records.filter((record) => record.table === table && record.tag === tag).flatMap(({ at }) => this.handle.getFeatureLookups(table, at))));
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
