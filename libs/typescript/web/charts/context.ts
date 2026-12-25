import { Format } from '@rasm/format/format';
import { Locale } from '@rasm/format/locale';
import { MotionPolicy } from '@rasm/web-motion/policy';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Transition } from '@rasm/web-motion/transition';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html, HtmlSubscription } from 'effect/ui/html';
import { ChartTheme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULT_THEME = ChartTheme.make({});

// --- [TYPES] ---------------------------------------------------------------------------

const Environment = Schema.Struct({ locale: Locale, format: Schema.instanceOf(Format), theme: ChartTheme, budget: Schema.Int, transition: Transition, moves: Schema.Boolean, direction: Schema.Literals(['ltr', 'rtl']) });

const Message = UiSchema.TaggedEnum({ Preferred: { reduced: Schema.Boolean } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ChartContext = Object.assign(
    Html.component({
        name: 'ChartContext',
        props: Schema.Struct({ locale: Locale, format: Schema.optionalKey(Environment.fields.format), theme: Schema.optionalKey(ChartTheme), budget: Schema.optionalKey(Schema.Int), transition: Schema.optionalKey(Transition) }),
        model: Schema.Struct({ reduced: Schema.Boolean }),
        message: Message,
        reads: { motion: { provider: MotionPolicy, optional: true } },
        shares: {
            value: ({ model, props: { locale, format = Format.of(locale), theme = DEFAULT_THEME, budget = 1000, transition = MotionScheme.default.transitions['spatial-slow'] }, reads }) => {
                const moves = reads.motion === undefined ? !model.reduced : reads.motion === 'system';
                return { locale, format, theme, budget, transition: moves ? transition : Transition.instant, moves, direction: locale.getTextInfo().direction ?? ('ltr' as const) };
            },
            schema: Environment,
        },
    }).make({ init: () => ({ reduced: false }), subscriptions: () => [HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => Message.Preferred({ reduced }))], update: { Preferred: ($, { reduced }) => $.set({ reduced }) }, parts: (p) => p.props }),
    { Environment },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChartContext };
