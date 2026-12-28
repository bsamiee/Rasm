"""Work written as generators that yield the share done and return their result, so a caller can show it and close it to stop."""

from collections.abc import Generator
from contextlib import closing

# --- [OPERATIONS] -----------------------------------------------------------------------


def portion[T](steps: Generator[float, None, T], /, *, start: float, share: float) -> Generator[float, None, T]:
    """Runs one operation inside a longer one that has done `start` of its work, of which the operation is `share`.

    Returns:
        What the operation returns.

    Yields:
        Share of the longer operation done.
    """
    with closing(steps):
        while True:
            try:
                done = next(steps)
            except StopIteration as finished:
                result: T = finished.value
                return result
            yield start + share * done


def run_steps[T](steps: Generator[float, None, T], /) -> T:
    """Runs an operation to its end without stopping between its steps."""
    while True:
        try:
            next(steps)
        except StopIteration as finished:
            result: T = finished.value
            return result


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["portion", "run_steps"]
