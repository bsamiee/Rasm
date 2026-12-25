import { offsetPath } from 'paper/offset';
import { Path } from '#/path';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parallel = (path: Path, distance: number, join?: typeof Path.Join.Type): Path => Path.fromHandles(path.toHandles().flatMap((contour) => offsetPath(contour, -distance, join && Path.Join.options(join))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { parallel };
