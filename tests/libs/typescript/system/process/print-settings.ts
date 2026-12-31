import { main } from '@rasm/process/main.node';
import { Cause, Config, ConfigProvider, Console, Context, Effect, Option, Runtime, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const configuration = Config.all({ host: Config.String('host'), port: Config.Int('port'), regionName: Config.String('regionName'), literalName: Config.String('literalName'), home: Config.String('HOME'), profile: Config.String('USERPROFILE'), fail: Config.Boolean('fail').pipe(Config.withDefault(false)) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encode = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

main({ name: 'ingest', providers: [ConfigProvider.fromUnknown({ host: 'given', port: 4100 }), ConfigProvider.fromUnknown({ port: 4200 })] })(
    Effect.gen(function* () {
        const { fail, ...settings } = yield* configuration;
        yield* Config.Int('interruptExitCode').pipe(Config.option, Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: (code) => Effect.failCause(Cause.annotate(Cause.interrupt(), Context.make(Runtime.InterruptExitCode, code))) })));
        yield* Effect.addFinalizer(() => Console.log('released'));
        yield* Console.log(yield* encode(settings));
        return yield* fail ? Object.assign(new Cause.UnknownError(settings, 'refused'), { [Runtime.errorExitCode]: 23 }) : Effect.never;
    }).pipe(Effect.scoped),
);
