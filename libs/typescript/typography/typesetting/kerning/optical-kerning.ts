import { StyleTag } from '@rasm/harfbuzz/types';
import { Array, Cache, Data, Effect, Number, Option, Order, Struct } from 'effect';
import type { TypesettingError } from '#/errors';
import type { FontFace } from '#/font/face';
import type { FontInstance } from '#/font/instance';
import { JoinKerning } from '#/kerning/join';
import { LetterKerning } from '#/kerning/letter';
import { KerningProfile } from '#/kerning/profile';
import { CharacterStyle } from '#/style/character';
import type { BidiLevels } from '#/text/bidi-levels';
import { TextDirection } from '#/text/direction';
import { ScriptRun } from '#/text/script-run';
import type { Segmentation } from '#/text/segmentation';
import type { ShapedText } from '#/text/shaped-text';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const CHUNKS = /\P{White_Space}+/gv;
const LETTER = /\p{L}/v;
const RULES: Partial<Record<ScriptRun['spacing'], Rule>> = { other: LetterKerning, cursive: JoinKerning };

// --- [TYPES] ---------------------------------------------------------------------------

type Optical = Extract<CharacterStyle['kerning'], { readonly _tag: 'Optical' }>;
type Run = { readonly span: Span; readonly font: FontInstance };
type Item = { readonly run: Run; readonly script: ScriptRun; readonly level: number; readonly shaped: ShapedText };
type Unit = Run & { readonly word: Span; readonly item: Item; readonly cut: boolean };
type Subject = Pick<FontInstance, 'synthesis' | 'character'> & { readonly face: FontFace; readonly script: string };
type Calibrated = {
    readonly fit: Option.Option<{ readonly language: string; readonly pairs: number } & Option.Option.Value<Optical['prior']>>;
    readonly kern: (pair: {
        readonly text: string;
        readonly preceding: Unit;
        readonly following: Unit;
        readonly left: KerningProfile;
        readonly right: KerningProfile;
        readonly side: 'left' | 'right';
        readonly metricsKerning: number;
        readonly scale: number;
    }) => Option.Option<{ readonly kerning: number; readonly rise: number }>;
};
type Rule = { readonly units: (text: string, word: Span) => readonly Span[]; readonly separators: RegExp; readonly calibrate: (context: Subject & Optical) => Effect.Effect<Calibrated, TypesettingError> };
type Calibrations = Cache.Cache<Subject & { readonly rule: Rule; readonly settings: Optical }, Calibrated, TypesettingError>;
type Facing = { readonly preceding: Unit; readonly following: Unit; readonly point: Span; readonly direction: TextDirection; readonly rule: Rule; readonly owner: Item };

class Session extends Data.Class<{ readonly bidi: BidiLevels; readonly segmentation: Segmentation; readonly runs: readonly Run[]; readonly calibrations: Calibrations }> {
    readonly #chunks = Span.locate(Array.fromIterable(this.bidi.text.matchAll(CHUNKS)).map((chunk) => ({ span: Span.between(chunk.index, chunk.index + chunk[0].length) })));
    readonly #profiles = new Map<Unit, Map<number, Map<number, KerningProfile>>>();
    readonly #kernings = new Map<Item, Map<Item, ReturnType<FontInstance['kerning']>>>();
    readonly #units = this.runs
        .filter(isOptical)
        .flatMap((run) => ScriptRun.of(this.bidi.text, run.span).flatMap((script) => this.bidi.runs(script.span).flatMap(({ span, level, direction }) => this.place({ run, level, script: new ScriptRun({ ...script, span }), shaped: run.font.shape(this.bidi.text, { span, script: script.code, direction }) }))));
    readonly #order = this.bidi.visual(Span.of(this.bidi.text));
    readonly #position = new Map(this.#order.map((logical, index) => [logical, index] as const));
    readonly #extents = Array.sortWith(
        this.#units.map((unit) => {
            const positions = Array.map(Array.range(unit.span.start, unit.span.end - 1), (offset) => this.#position.get(offset) ?? 0);
            return { unit, low: Number.ReducerMin.combineAll(positions), high: Number.ReducerMax.combineAll(positions) };
        }),
        Struct.get('low'),
        Order.Number,
    );
    readonly #candidates = Map.groupBy(
        Array.window(this.#units, 2).filter(([preceding, following]) => !following.cut && Option.isSome(choose(preceding, following, this.bidi.text.slice(preceding.span.end, following.span.start)))),
        ([, { span }]) => this.runs.find((run) => run.span.contains(span.start - 1)),
    );

    place(item: Item): readonly Unit[] {
        const { text } = this.bidi;
        const scriptSpan = item.script.span;
        const starts = new Set(item.shaped.clusters().map(({ span }) => span.start));
        const rule = LETTER.test(scriptSpan.slice(text)) ? RULES[item.script.spacing] : undefined;
        const pieces = this.#chunks.overlapping(scriptSpan).flatMap(({ span: word }) => {
            const numbers = this.segmentation.wordsIn(word).flatMap(({ kind, span }) => (kind === 'number' ? [span] : []));
            const letters = (rule?.units(text, word) ?? []).filter(({ start }) => !numbers.some((number) => number.contains(start)));
            return Array.sortWith([...numbers, ...letters], Struct.get('start'), Order.Number)
                .filter((span) => span.overlaps(scriptSpan))
                .map((span) => ({ span: span.clip(scriptSpan), word, cut: span.start < scriptSpan.start }));
        });
        const [, grouped] = Array.mapAccum(pieces, { group: 0, end: -1 }, (open, piece) => {
            const group = open.end === piece.span.start && !starts.has(piece.span.start) ? open.group : open.group + 1;
            return [
                { group, end: piece.span.end },
                { ...piece, group },
            ] as const;
        });
        return Array.match(grouped, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => left.group === right.group) }).map((group) => ({ ...Struct.pick(Array.headNonEmpty(group), ['word', 'cut']), span: Span.hull(Array.map(group, Struct.get('span'))), font: item.run.font, item }));
    }
    facing(point: Span): Option.Option<Facing> {
        const direction = this.bidi.directionAt(point.start - 1);
        const gap = (this.#position.get(point.start - 1) ?? 0) + TextDirection.toVisual(direction, 0, -1)[0];
        const left = this.#extents.findLast(({ low }) => low <= gap);
        const right = this.#extents.find(({ high }) => high > gap);
        const facing = (before: NonNullable<typeof left>, after: NonNullable<typeof right>) => {
            const [preceding, following] = TextDirection.toVisual(direction, before.unit, after.unit);
            const between = Array.sort(this.#order.slice(before.high + 1, after.low), Order.Number)
                .map((logical) => this.bidi.text.charAt(logical))
                .join('');
            return preceding.span.start < point.start && following.span.start >= point.start ? Option.map(choose(preceding, following, between), (choice) => ({ ...choice, preceding, following, point, direction })) : Option.none();
        };
        return left === undefined || right === undefined ? Option.none() : facing(left, right);
    }
    kernRun(run: Run) {
        const candidates = this.#candidates.get(run) ?? [];
        const faced = candidates.flatMap(([, following]) => Option.toArray(this.facing(following.span)));
        return Effect.map(
            Effect.forEach(faced, (facing) => this.kern(facing, run.font.character.size)),
            (kerned) => ({ span: run.span, rows: kerned.flatMap(({ row }) => Option.toArray(row)), unplacedCount: candidates.length - faced.length + kerned.filter(Struct.get('isUnplaced')).length, calibrated: kerned.flatMap(({ calibrated }) => Option.toArray(calibrated)) }),
        );
    }
    calibration({ rule, owner: { run, script } }: Facing) {
        const { face, synthesis, character } = run.font;
        const settings = CharacterStyle.Kerning.guards.Optical(character.kerning) ? character.kerning : CharacterStyle.Kerning.cases.Optical.make({});
        const { size, leading, kerning } = CharacterStyle.of();
        const sized = character.opticalSizing === 'auto' && face.axes.some(({ tag }) => tag === StyleTag.OPTICAL_SIZE);
        const subject = { rule, settings, face, synthesis, character: CharacterStyle.make({ ...character, tracking: 0, leading, kerning, ...(!sized && { size }) }), script: script.code };
        return Effect.all({ isCached: Cache.has(this.calibrations, subject), calibrated: Cache.get(this.calibrations, subject) });
    }
    kern(facing: Facing, size: number) {
        const { preceding, following, point, direction, owner } = facing;
        return Effect.map(this.calibration(facing), ({ calibrated, isCached }) => {
            const { unitsPerEm } = following.font.face;
            const bandsPerEm = Math.max(preceding.font.face.unitsPerEm, unitsPerEm);
            const scale = preceding.font.character.size / following.font.character.size;
            const own = this.profile(preceding, bandsPerEm, scale);
            const [left, right] = TextDirection.toVisual(direction, own, this.profile(following, bandsPerEm, 1));
            const adjacent = preceding.item.level === following.item.level && this.bidi.levels.slice(preceding.span.end, following.span.start).every((level) => level === following.item.level);
            const metricsKerning = adjacent && preceding.font.face === following.font.face && scale === 1 ? this.metricsKerning(preceding, following) : 0;
            const applied = preceding.item === following.item ? metricsKerning : 0;
            const adjustment = calibrated.kern({ text: this.bidi.text, preceding, following, left, right, side: TextDirection.toPhysical(direction, 'end'), metricsKerning, scale }).pipe(
                Option.orElseSome(() => ({ kerning: metricsKerning, rise: 0 })),
                Option.map(({ kerning, rise }) => ({ kerning: Math.max(kerning, -own.advance), rise })),
                Option.filter(({ kerning, rise }) => Math.abs(kerning - applied) >= 1 / unitsPerEm || rise !== 0),
            );
            const isUnplaced = Option.exists(adjustment, ({ rise }) => rise !== 0 && following.span.start !== point.start);
            const em = following.font.character.size / size;
            return {
                row: isUnplaced ? Option.none() : Option.map(adjustment, ({ kerning, rise }) => ({ index: point.start, length: point.length, kerning: kerning * em, metricsKerning: metricsKerning * em, baselineShift: rise })),
                isUnplaced,
                calibrated: isCached ? Option.none() : Option.map(calibrated.fit, (fit) => ({ face: owner.run.font.face, script: owner.script.code, ...fit })),
            };
        });
    }
    metricsKerning(preceding: Unit, following: Unit) {
        const { run, level, script } = following.item;
        const options = () => ({
            span: Span.between(preceding.item.script.span.start, script.span.end),
            direction: TextDirection.ofLevel(level),
            features: this.runs.slice(this.runs.indexOf(preceding.item.run), this.runs.indexOf(run) + 1).flatMap(({ span: { start, end }, font }) => Object.entries(font.character.resolveFeatures(false)).map(([tag, value]) => ({ tag, value, start, end }))),
        });
        return this.#kernings.getOrInsertComputed(preceding.item, () => new Map()).getOrInsertComputed(following.item, () => run.font.kerning(this.bidi.text, options()))(preceding.span, following.span) / run.font.character.size;
    }
    profile(unit: Unit, bandsPerEm: number, scale: number) {
        const { shaped, run } = unit.item;
        const { character } = run.font;
        return this.#profiles
            .getOrInsertComputed(unit, () => new Map())
            .getOrInsertComputed(bandsPerEm, () => new Map())
            .getOrInsertComputed(scale, () => KerningProfile.of(character.tracking === 0 ? shaped.slice(unit.span) : shaped.reshape({ span: unit.span, font: run.font.restyle(CharacterStyle.make({ ...character, tracking: 0 })) }), { bandsPerEm, scale }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isOptical = ({ font }: Run) => CharacterStyle.Kerning.guards.Optical(font.character.kerning);
const choose = (preceding: Unit, following: Unit, separator: string): Option.Option<Pick<Facing, 'rule' | 'owner'>> => {
    const lettered = [preceding, following].flatMap(({ item }) => (LETTER.test(item.script.span.slice(item.shaped.text)) ? [item] : []));
    const codes = lettered.map(({ script }) => script.code);
    const paired = codes.length === 2 ? codes[0] === codes[1] : separator.length === 0;
    return Array.findFirst(lettered, (owner) => Option.map(Option.fromUndefinedOr(RULES[owner.script.spacing]), (rule) => ({ rule, owner }))).pipe(Option.filter(({ rule }) => paired && rule.separators.test(separator)));
};
const opticalKerning = Effect.fn('opticalKerning')(function* (bidi: BidiLevels, segmentation: Segmentation, runs: readonly Run[]) {
    const calibrations: Calibrations = yield* Cache.make({ capacity: Infinity, lookup: ({ rule, settings, ...subject }: Subject & { readonly rule: Rule; readonly settings: Optical }) => rule.calibrate({ ...subject, ...settings }) });
    const sessions = runs.some(isOptical) ? [new Session({ bidi, segmentation, runs, calibrations })] : [];
    return yield* Effect.forEach(Array.cartesian(sessions, runs), ([session, run]) => session.kernRun(run));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { opticalKerning };
