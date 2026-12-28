"""Long work written as generators, which yield the share done and return their result, so a caller can show it and stop it by closing it."""

from collections.abc import Callable, Generator
from contextlib import closing

from expression import Error, Ok

from rasm.records.faults import Outcome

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


def chained[A, B](steps: Generator[float, None, Outcome[A]], then: Callable[[A], Generator[float, None, Outcome[B]]], /, *, share: float) -> Generator[float, None, Outcome[B]]:
    """Runs an operation that takes `share` of the time, then the one that goes on with its value.

    Returns:
        What the second returns, or the faults of the first.

    Yields:
        Share of both done.
    """
    match (yield from portion(steps, start=0.0, share=share)):
        case Ok(value):
            return (yield from portion(then(value), start=share, share=1.0 - share))
        case Error(faults):
            return Error(faults)


def run_steps[T](steps: Generator[float, None, T], /) -> T:
    """Runs an operation to its end without stopping between its steps."""
    while True:
        try:
            next(steps)
        except StopIteration as finished:
            result: T = finished.value
            return result


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["chained", "portion", "run_steps"]
