import type { Document, Story, XmlStory } from 'adobe:indesign';
import { Array, Number, Result } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const overset = ({ stories }: Document): readonly string[] => {
    const every = stories.everyItem();
    return Array.filterMap(Array.zip(every.overflows, every.id), ([overflows, id]) => (overflows ? Result.succeed(stories.itemByID(id).toSpecifier()) : Result.failVoid));
};
const oversetCharacters = (story: Story | XmlStory): number => story.length - Number.sumAll(Array.map(story.textContainers, ({ characters }) => characters.length));

// --- [EXPORTS] -------------------------------------------------------------------------

export { overset, oversetCharacters };
