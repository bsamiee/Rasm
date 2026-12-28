"""Project configuration persisted across file sessions."""

from contextlib import ExitStack
from pathlib import Path
from urllib.parse import urlsplit
from uuid import uuid4

import bpy
import msgspec

from rasm.blend_files.assets.libraries import AssetLibrary
from rasm.blend_files.projects import Project
from rasm.records.faults import Reason, shown
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_project_variables_preserve_types_and_order_across_failed_edits_and_reopen(tmp_path: Path) -> None:
    """A failed library replacement must undo a variable type change before the next save."""
    library_id = uuid4()
    library = AssetLibrary(name="Props", source=tmp_path / "props", uuid=library_id)
    declaration = Project(name="Sequence", root=tmp_path / "sequence", variables={"shot": (12, "Slate"), "plates": tmp_path / "plates"}, libraries=(library,))
    with ExitStack() as session:
        current = settled(declaration.create())
        session.callback(bpy.ops.project.close, skip_save_check=True, use_factory_startup=True)
        initial = Project.current()
        assert initial is not None
        assert tuple(initial.variables.items()) == (("shot", (12, "Slate")), ("plates", (tmp_path / "plates", "")))
        remote = msgspec.structs.replace(library, source=urlsplit("https://assets.example.org/props/"))
        changes = msgspec.structs.replace(declaration, variables={"shot": "12A", "scale": 0.5})
        refused(msgspec.structs.replace(changes, libraries=(remote,)).apply(), Reason.INVALID, subject=shown(library_id))
        rolled_back = Project.current()
        assert rolled_back is not None
        assert tuple(rolled_back.variables.items()) == tuple(initial.variables.items())
        assert tuple(row.type for row in current.variables) == ("INTEGER", "STRING")
        assert rolled_back.libraries == initial.libraries
        assert not current.is_dirty

        settled(changes.apply())
        bpy.ops.project.close(skip_save_check=True, use_factory_startup=True)
        assert bpy.data.project is None
        current = settled(Project(name=declaration.name, root=declaration.root).open())
        assert tuple(row.type for row in current.variables) == ("STRING", "STRING", "FLOAT")
        reopened = Project.current()
        assert reopened is not None
        assert tuple(reopened.variables.items()) == (("shot", ("12A", "Slate")), ("plates", (tmp_path / "plates", "")), ("scale", (0.5, "")))
        assert reopened.libraries == initial.libraries
