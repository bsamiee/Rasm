import type indesign from 'adobe:indesign';

// --- [OPERATIONS] ----------------------------------------------------------------------

const scriptPreferences = ({ MeasurementUnits, UserInteractionLevels }: Pick<typeof indesign, 'MeasurementUnits' | 'UserInteractionLevels'>) => ({ enableRedraw: false, measurementUnit: MeasurementUnits.POINTS, userInteractionLevel: UserInteractionLevels.NEVER_INTERACT });

// --- [EXPORTS] -------------------------------------------------------------------------

export { scriptPreferences };
