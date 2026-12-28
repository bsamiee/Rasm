"""Files kept out of sight until the frame they belong to is whole."""

from collections.abc import Iterable
from contextlib import ExitStack
from functools import partial
import os
from pathlib import Path

import bpy
from expression.extra.result import catch

from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.traversal import nested
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import remove_folder

# --- [OPERATIONS] -----------------------------------------------------------------------


def write_aside(scope: ExitStack, scene: bpy.types.Scene, folder: str, /) -> Outcome[None]:
    """Sends everything a scene writes to a folder of this name beside where each file belongs, until the scope unwinds.

    `bring_in` puts the files in place. A node in a linked library keeps its own path.

    Returns:
        Nothing, or the faults of a path Blender refused.
    """
    path = scene.render.filepath
    head = path[: len(path) - len(os.path.split(path)[1])]
    trees = nested(effect.node_group for effect in scene.compositor_effects if effect.node_group is not None)
    nodes = (node for tree in trees if tree.is_editable for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))
    own = write(scene.render, {"filepath": f"{head}{folder}/{path[len(head) :]}"}, scope=scope)
    routed = accumulated(write(node, {"directory": f"{node.directory}{'' if node.directory.endswith(('/', os.sep)) else '/'}{folder}/"}, scope=scope) for node in nodes)
    return combined(own, routed).map(lambda *_: None)


def bring_in(paths: Iterable[str], folder: str, /) -> Outcome[tuple[Path, ...]]:
    """Moves every file of the folders that hold these paths to where it belongs, each at once, and removes what earlier attempts left under a name with the same start.

    Returns:
        Each file in its place, those beside the given ones included.
    """
    asides = dict.fromkeys(parent for path in map(Path, paths) for parent in path.parents if parent.name == folder)

    def moved(aside: Path) -> tuple[Path, ...]:
        def place(file: Path) -> Path:
            target = aside.parent / file.relative_to(aside)
            target.parent.mkdir(parents=True, exist_ok=True)
            return file.replace(target)

        return tuple(place(file) for file in sorted(aside.rglob("*")) if file.is_file())

    def finished(aside: Path) -> Outcome[tuple[Path, ...]]:
        start = folder.rpartition("_")[0]
        leftovers = (left for left in aside.parent.glob(f"{start}_*") if left.is_dir())
        placed = catch(moved, exception=OSError)(aside).map_error(partial(Fault.of, Reason.UNWRITABLE, aside.parent))
        return placed.bind(lambda files: accumulated(map(remove_folder, leftovers)).map(lambda _: files))

    return accumulated(map(finished, asides)).map(lambda groups: tuple(file for group in groups for file in group))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bring_in", "write_aside"]
