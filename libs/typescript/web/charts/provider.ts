import { Format } from '@rasm/intl/format';
import { Locale } from '@rasm/intl/locale';
import { LocaleKey } from '@rasm/intl/locale-key';
import { MotionPolicy } from '@rasm/web-motion/policy';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Transition } from '@rasm/web-motion/transition';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html, HtmlSubscription } from 'effect/ui/html';
import { ChartTheme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULT_THEME = ChartTheme.make({});

const ENGLISH = new Intl.Locale('en');

// --- [TYPES] ---------------------------------------------------------------------------

const Environment = Schema.Struct({ locale: Locale, format: Schema.instanceOf(Format), theme: ChartTheme, markBudget: Schema.Int, transition: Transition, hasMotion: Schema.Boolean, direction: Schema.Literals(['ltr', 'rtl']) });

const Message = UiSchema.TaggedEnum({ Preferred: { reduced: Schema.Boolean } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ChartProvider = Object.assign(
    Html.component({
        name: 'ChartProvider',
        props: Schema.Struct({ locale: Schema.optionalKey(Locale), format: Schema.optionalKey(Environment.fields.format), theme: Schema.optionalKey(ChartTheme), markBudget: Schema.optionalKey(Schema.Int), transition: Schema.optionalKey(Transition) }),
        model: Schema.Struct({ reduced: Schema.Boolean }),
        message: Message,
        reads: { motion: { provider: MotionPolicy, optional: true }, language: { provider: LocaleKey, optional: true } },
        shares: {
            value: ({ model, reads, props: { locale = reads.language ?? ENGLISH, format = Format.of(locale), theme = DEFAULT_THEME, markBudget = 1000, transition = MotionScheme.default.transitions['spatial-slow'] } }) => {
                const hasMotion = reads.motion === undefined ? !model.reduced : reads.motion === 'system';
                return { locale, format, theme, markBudget, transition: hasMotion ? transition : Transition.instant, hasMotion, direction: locale.getTextInfo().direction ?? ('ltr' as const) };
            },
            schema: Environment,
        },
    }).make({ init: () => ({ reduced: false }), subscriptions: () => [HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => Message.Preferred({ reduced }))], update: { Preferred: ($, { reduced }) => $.set({ reduced }) }, parts: (p) => p.props }),
    { Environment },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChartProvider };
