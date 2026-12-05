import { Effect, Option, Schema, Struct } from 'effect';
import { JustificationRank } from '#/style/justification-rank';

// --- [MODELS] --------------------------------------------------------------------------

const PositiveInt = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));
const Groups = Schema.Struct({
    groups: Schema.Array(Schema.String.annotate({ description: 'ICU joining group (Beh, FarsiYeh)' })),
    except: Schema.Boolean.annotate({ description: 'Every joining group outside listed groups' }).pipe(Schema.withConstructorDefault(Effect.succeed(false))),
});
const Next = Schema.TaggedUnion({ End: {}, Letter: { groups: Schema.OptionFromOptionalKey(Groups).pipe(Schema.withConstructorDefault(Effect.succeedNone)) } }).annotate({
    description: 'Letter following pair in the join, End when pair closes join',
});
const Place = Schema.Struct({
    rank: JustificationRank,
    stage: Schema.Literals(['text', 'line'])
        .annotate({ description: 'text elongates before line breaking and reflows lines, line fits slack after line breaking' })
        .pipe(Schema.withConstructorDefault(Effect.succeed('line'))),
    ...Struct.Record(['before', 'after'], Schema.OptionFromOptionalKey(Groups.annotate({ description: 'Letter beside the place, any when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone))),
    next: Schema.OptionFromOptionalKey(Next).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
});
const Elongated = {
    lower: PositiveInt.annotate({ description: 'Nuqta per text-stage place, fewest per line-stage place' }),
    upper: PositiveInt.annotate({ description: 'Most nuqta per line-stage place' }),
    fractional: Schema.Boolean.annotate({ description: 'Tatweels narrow to the exact length, whole tatweels when false' }).pipe(Schema.withConstructorDefault(Effect.succeed(false))),
    places: Schema.Array(Place)
        .annotate({ description: 'Each word elongates at its lowest-rank matching letter pair' })
        .pipe(Schema.withConstructorDefault(Effect.sync(() => naskh()))),
    limit: Schema.OptionFromOptionalKey(PositiveInt.annotate({ description: 'Most places per run at text stage, per run and rank at line stage, every fitting place when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
};
const Kashida = Schema.TaggedUnion({ None: {}, Tatweel: Elongated, Stretched: Elongated })
    .annotate({ description: 'Tatweel elongates by tatweel characters, Stretched by jalt alternates, then tatweels' })
    .check(Schema.makeFilter((kashida) => kashida._tag === 'None' || kashida.lower <= kashida.upper, { expected: 'lower <= upper' }))
    .pipe((schema) => Object.assign(schema, { elongated: schema.isAnyOf(['Tatweel', 'Stretched']) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const naskh = () => {
    const among = (...groups: readonly string[]) => Option.some(Groups.make({ groups }));
    const notYeh = Option.some(Groups.make({ groups: ['Yeh', 'FarsiYeh'], except: true }));
    const end = Option.some(Next.cases.End.make({}));
    return [
        { rank: 2, after: among('NoJoiningGroup') },
        { rank: 3, before: among('Seen') },
        { rank: 3, before: among('Sad'), after: notYeh },
        { rank: 3, before: among('Sad'), next: Option.some(Next.cases.Letter.make({})) },
        { rank: 4, after: among('TehMarbuta', 'Heh', 'Dal'), next: end },
        { rank: 5, after: among('Alef', 'Tah', 'Lam', 'Kaf', 'Gaf'), next: end },
        { rank: 6, after: among('Beh'), next: Option.some(Next.cases.Letter.make({ groups: among('Reh', 'Yeh', 'FarsiYeh') })) },
        { rank: 7, after: among('Waw', 'Ain', 'Qaf', 'Feh'), next: end },
        { rank: 8, after: notYeh, next: end },
    ].map((row) => Place.make(row));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kashida };
