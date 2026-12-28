import { ReasonError } from '@rasm/errors/reason';
import { Duration, Exit, Match, Option, Schema } from 'effect';
import { createSourceIndex, ErrorCode, ParseError } from 'sh-syntax';

// --- [VALUES] --------------------------------------------------------------------------

const REFUSALS = ['Braces', 'Delimiter', 'Position', 'Value'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

class ShellError extends ReasonError.tagged<ShellError>()(
    'ShellError',
    { Syntax: { offset: Schema.Option(Schema.Int), incomplete: Schema.Boolean }, Dialect: {}, Interpolation: { expression: Schema.Int, kind: Schema.Literals([...REFUSALS, 'Escape']) }, Edit: { offset: Schema.Int, kind: Schema.Literals([...REFUSALS, 'Overlap']) }, Unavailable: {} },
    { severity: { Syntax: 'Info', Dialect: 'Info', Interpolation: 'Info', Edit: 'Info', Unavailable: 'Warn' } },
) {
    static readonly fromParser = Match.type<{ readonly cause: unknown; readonly binary: string; readonly source: string }>().pipe(
        Match.when({ cause: Match.instanceOf(ParseError) }, ({ cause, binary, source }) => ShellError.of({ _tag: 'Syntax', offset: Option.map(Option.fromUndefinedOr(cause.pos), ({ offset }) => createSourceIndex(source)(offset)), incomplete: cause.incomplete }, binary, cause)),
        Match.when({ cause: { code: ErrorCode.Language } }, ({ cause, binary }) => ShellError.of({ _tag: 'Dialect' }, binary, cause)),
        Match.orElse(({ cause, binary }) => ShellError.of({ _tag: 'Unavailable' }, binary, cause)),
    );

    static readonly timeToLive = <A>(exit: Exit.Exit<A, ShellError>): Duration.Duration => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShellError };
