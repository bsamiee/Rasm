import { UxpHost } from '@rasm/uxp/plugin';
import { InDesign } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const suppressDialogs = InDesign.use(({ app, MeasurementUnits, UserInteractionLevels }) => UxpHost.preserve(app.scriptPreferences, { enableRedraw: false, measurementUnit: MeasurementUnits.POINTS, userInteractionLevel: UserInteractionLevels.NEVER_INTERACT }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { suppressDialogs };
