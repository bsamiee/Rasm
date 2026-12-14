"""Directory removals that discard every failure."""

from collections.abc import Iterable
import shutil
from typing import override, Self

from mypy.nodes import CallExpr
from refurb.checks.common import is_true_literal

from .rules import File, Rule

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorDiscardedRemovalFailure(Rule):
    """`shutil.rmtree` passing `ignore_errors=True`, which hides each entry it could not delete from the caller.

    Bad:

    ```
    shutil.rmtree(folder, ignore_errors=True)
    ```

    Good:

    ```
    catch(shutil.rmtree, exception=OSError)(folder)
    ```
    """

    code = 110
    categories = ("function",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports the flag by keyword and by position."""

        def ignoring(call: CallExpr) -> bool:
            return any(
                is_true_literal(value) and (name == "ignore_errors" or (index == 1 and all(kind.is_positional() for kind in call.arg_kinds[:2])))
                for index, (name, value) in enumerate(zip(call.arg_names, call.args))
            )

        return (
            cls.at(call, f"`{file.line(call.callee)}` with `ignore_errors=True` discards every removal failure, call `catch(shutil.rmtree, exception=OSError)` and recover `FileNotFoundError` alone")
            for _, call in file.calls((f"{shutil.__name__}.rmtree",))
            if ignoring(call)
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorDiscardedRemovalFailure",)
