import { Array, Effect, Predicate, Record, Schema, SchemaTransformation, Stream, Tuple } from 'effect';
import { Csv } from 'effect/encoding';
import type { Face } from '#/font/face';

// --- [MODELS] --------------------------------------------------------------------------

const Character = Schema.String.check(Schema.isPattern(/^(?:0[Xx])?[\dA-Fa-f]{1,6}$/u)).pipe(
    Schema.decodeTo(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 0x10_ff_ff })), SchemaTransformation.transform({ decode: (cell) => Number.parseInt(cell, 16), encode: (point) => point.toString(16) })),
    Schema.decodeTo(Schema.String.check(Schema.isPattern(/^\P{Cs}$/u)), SchemaTransformation.transform({ decode: String.fromCodePoint, encode: (character) => character.codePointAt(0) ?? 0 })),
);
class CharacterSets extends Schema.Class<CharacterSets, { readonly brand: unique symbol }>('CharacterSets')({ sets: Schema.Record(Schema.String, Schema.Array(Character)) }) {
    static readonly decode = Effect.fn('CharacterSets.decode')(function* (tsv: string) {
        const rows = yield* Stream.make(tsv).pipe(Stream.pipeThroughChannel(Csv.decodeString({ delimiter: '\t', headers: true, ignoreEmptyLines: true })), Stream.runCollect);
        return yield* Schema.decodeEffect(CharacterSets)({ sets: Record.map(Array.groupBy(rows.flatMap(Record.toEntries), Tuple.get(0)), (entries) => Array.map(entries, Tuple.get(1)).filter(Predicate.isTruthy)) });
    });

    supported(face: Pick<Face, 'covers'>) {
        return CharacterSets.make({ sets: Record.map(this.sets, (characters) => characters.filter((character) => face.covers(character))) });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CharacterSets };
