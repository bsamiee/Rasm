import process from 'node:process';
import { WriteStream } from 'node:tty';
import type { ThemeMode } from '@opentui/core';
import { Effect, Match, Option, Schema } from 'effect';
import { TuiError } from '#/errors';
import { TuiTokens } from '#/theme/tokens';

// --- [MODELS] --------------------------------------------------------------------------

class TerminalCapabilities extends Schema.Opaque<TerminalCapabilities>()(
    Schema.Struct({
        isTty: Schema.Boolean,
        colorDepth: TuiTokens.ColorDepth,
        term: Schema.optional(Schema.String),
        appearance: Schema.Literals(['dark', 'light'] satisfies readonly ThemeMode[]),
        columns: Schema.Int,
        rows: Schema.Int,
    }),
) {
    static readonly detect = (io: { readonly stdin?: { readonly isTTY?: boolean | undefined } | undefined; readonly stdout?: { readonly isTTY?: boolean | undefined; readonly columns?: number | undefined; readonly rows?: number | undefined } | undefined; readonly env?: NodeJS.ProcessEnv | undefined } = {}) =>
        Effect.suspend(() => {
            const env = io.env ?? process.env;
            const stdout = io.stdout ?? process.stdout;
            return Schema.decodeUnknownEffect(TerminalCapabilities)({
                isTty: (io.stdin ?? process.stdin).isTTY === true && stdout.isTTY === true,
                colorDepth: WriteStream.prototype.getColorDepth(env),
                term: env['TERM'],
                appearance: Option.fromNullishOr(env['COLORFGBG']?.split(';').at(-1)).pipe(
                    Option.flatMap(Schema.decodeOption(Schema.FiniteFromString)),
                    Option.exists((background) => background >= 7 && background !== 8),
                )
                    ? 'light'
                    : 'dark',
                columns: stdout.columns ?? 80,
                rows: stdout.rows ?? 24,
            });
        }).pipe(Effect.orDie);

    static readonly requireInteractive = (capabilities: TerminalCapabilities): Effect.Effect<TerminalCapabilities, TuiError> =>
        Match.value(capabilities).pipe(
            Match.when({ isTty: false }, () => TuiError.of({ _tag: 'Capability', capability: 'tty' }, 'terminal')()),
            Match.when({ term: 'dumb' }, () => TuiError.of({ _tag: 'Capability', capability: 'interactive' }, 'terminal')()),
            Match.orElse(() => Effect.succeed(capabilities)),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TerminalCapabilities };
