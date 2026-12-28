"""Long work written as generators, which yield the share done and return their result, so a caller can show it and stop it by closing it."""

from collections import deque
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
    answer = list[T]()
    with closing(_answering(steps, answer)) as running:
        for done in running:
            yield start + share * done
    return answer[0]


def continued[A, B](outcome: Outcome[A], then: Callable[[A], Generator[float, None, Outcome[B]]], /) -> Generator[float, None, Outcome[B]]:
    """Runs an operation over a value that is there already.

    Returns:
        What the operation returns, or the faults in place of the value.

    Yields:
        Share of the operation done.
    """
    match outcome:
        case Ok(value):
            return (yield from then(value))
        case Error(faults):
            return Error(faults)


def chained[A, B](steps: Generator[float, None, Outcome[A]], then: Callable[[A], Generator[float, None, Outcome[B]]], /, *, share: float) -> Generator[float, None, Outcome[B]]:
    """Runs an operation that takes `share` of the time, then the one that goes on with its value.

    Returns:
        What the second returns, or the faults of the first.

    Yields:
        Share of both done.
    """
    first = yield from portion(steps, start=0.0, share=share)
    return (yield from continued(first, lambda value: portion(then(value), start=share, share=1.0 - share)))


def run_steps[T](steps: Generator[float, None, T], /) -> T:
    """Runs an operation to its end without stopping between its steps."""
    answer = list[T]()
    deque(_answering(steps, answer), maxlen=0)
    return answer[0]


def _answering[T](steps: Generator[float, None, T], answer: list[T], /) -> Generator[float]:
    """Yields the share done after each step, and puts what the steps return into a list."""
    answer.append((yield from steps))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["chained", "continued", "portion", "run_steps"]
