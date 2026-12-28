"""What a subject is drawn from: the library that forms its design, or the maps that hold it."""

from expression import Error

from rasm.mahak.rendering.drawings import Drawing, mapped
from rasm.mahak.rendering.prints import printed
from rasm.mahak.rendering.shaders import designed, Shaders
from rasm.mahak.subjects.captures import Captures
from rasm.mahak.subjects.catalog import Subject
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.maps import Maps
from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def surfaced(subject: Subject, source: Shaders | None, /) -> Outcome[Drawing]:
    """Resolves a subject into a surface ready to draw, a design by the shader source of a revision."""
    match subject.source:
        case Design(document=document) as design if source is not None:
            return (printed if document.printed else designed)(design, source, subject.name)
        case Design():
            return Error(Fault.of(Reason.UNMET, subject.name, member="--source, which forms it"))
        case Maps() as maps:
            return mapped(maps)
        case Captures():
            return Error(Fault.of(Reason.OUTSIDE, "draw", subject.word, member="a design or a map set"))
