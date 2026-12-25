import { Presence } from '@rasm/web-motion/presence';
import { SplitText } from '@rasm/web-motion/text/split';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Heading = Html.component({ name: 'Heading', props: Schema.Struct({ ...SplitText.Options.fields, width: Schema.optionalKey(Schema.Finite) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { width = 600, ...props } = h.props;
        return h.h1
            .attr('lang', props.locale)
            .style({ font: '32px/40px monospace', inlineSize: `${width}px`, ...Presence.style({ enter: { opacity: 0, y: '0.5em' } }) })
            .children(SplitText(h, { props }));
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SplitTextCases = Case.make(Heading, {
    word: { props: { ...SplitText.Options.make({ text: 'A library on concrete plinths', unit: 'word', reveal: 'load' }) } },
    grapheme: { props: { ...SplitText.Options.make({ text: 'Café 👩‍🔬', unit: 'grapheme', reveal: 'load' }) } },
    joined: { props: { ...SplitText.Options.make({ text: 'کتابخانه‌ی ملی 12', unit: 'grapheme', locale: 'fa', reveal: 'load' }) } },
    line: { props: { ...SplitText.Options.make({ text: 'A library on concrete plinths above the river', unit: 'line', reveal: 'load' }), width: 320 } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SplitTextCases };
