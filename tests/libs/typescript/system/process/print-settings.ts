import { main } from '@rasm/process/main.node';
import { Cause, Config, ConfigProvider, Console, Effect, Formatter } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

main({ name: 'ingest', preferences: [ConfigProvider.fromUnknown({ host: 'given', port: 'given' })] })(
    Effect.gen(function* () {
        const { fails, ...settings } = yield* Config.all({ host: Config.String('host'), port: Config.String('port'), region: Config.String('region'), home: Config.String('HOME'), fails: Config.Boolean('fails') });
        yield* Console.log(Formatter.formatJson(settings));
        return yield* fails ? new Cause.UnknownError(settings, 'refused') : Effect.never;
    }),
);
