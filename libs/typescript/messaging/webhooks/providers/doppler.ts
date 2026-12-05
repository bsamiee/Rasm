import { Schema, Struct } from 'effect';
import { Endpoint } from '#/endpoint';
import { Scheme } from '#/signing/scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Doppler = Endpoint.make({
    protocol: Scheme.doppler,
    payload: Schema.Struct({
        type: Schema.Literal('config.secrets.update'),
        config: Schema.Struct({
            ...Struct.Record(['name', 'environment', 'project', 'slug'], Schema.NonEmptyString),
            ...Struct.Record(['root', 'locked'], Schema.Boolean),
            ...Struct.Record(['initial_fetch_at', 'last_fetch_at'], Schema.NullOr(Schema.DateTimeUtcFromString)),
            created_at: Schema.DateTimeUtcFromString,
        }),
        project: Schema.Struct({
            ...Struct.Record(['id', 'slug', 'name'], Schema.NonEmptyString),
            description: Schema.NullOr(Schema.String),
            created_at: Schema.DateTimeUtcFromString,
        }),
        workplace: Schema.Struct(Struct.Record(['id', 'name'], Schema.NonEmptyString)),
        diff: Schema.Struct(Struct.Record(['added', 'removed', 'updated'], Schema.Array(Schema.NonEmptyString))),
    }),
    eventType: Struct.get('type'),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Doppler };
