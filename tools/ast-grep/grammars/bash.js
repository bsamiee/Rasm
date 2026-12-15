import { createRequire } from 'node:module';
import { join } from 'node:path';

// --- [CONSTANTS] -----------------------------------------------------------------------

const bash = createRequire(import.meta.url)(join(process.cwd(), 'grammar.js'));

// --- [EXPORTS] -------------------------------------------------------------------------

export default grammar(bash, {
    name: bash.grammar.name,
    supertypes: (_, original) => original.filter(({ name }) => !bash.grammar.inline.includes(name)),
    rules: {
        command_substitution: ($, original) => choice(...original.members, seq(choice(token(prec(1, /\$\{[\t\n ]/v)), '${|'), $._terminated_statement, token(prec(-1, '}')))),
    },
});
