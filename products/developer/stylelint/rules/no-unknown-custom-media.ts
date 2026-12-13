import { Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUnknownCustomMedia = defineRule({
    name: 'rasm/no-unknown-custom-media',
    messages: { rejected: (name: string) => `Unexpected unknown custom media query "${name}"` },
    meta: { url: 'https://drafts.csswg.org/mediaqueries-5/#custom-mq' },
    primary: Schema.Literal(true),
    secondary: { ignoreCustomMedia: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey) },
    prepare: (_primary, secondary) => ({ ignoreMedia: Values.compileMatcher(secondary.ignoreCustomMedia ?? []) }),
    check: ({ root, result, config }) => {
        const resolved = Sheet.resolve(root, result.stylelint.referenceRoots);
        return Sheet.index(root)
            .mediaFeatures()
            .filter(({ feature }) => feature.getName().startsWith('--') && !resolved.hasCustomMedia(feature.getName()) && !config.ignoreMedia(feature.getName()))
            .map(({ node, offset, feature }) => {
                const [, , start, end] = feature.getNameToken();
                return { node, message: 'rejected' as const, args: [feature.getName()] as const, span: { start: offset + start, end: offset + end + 1 } };
            });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownCustomMedia };
