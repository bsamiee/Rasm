"""Long work written as generators, which yield the share done and return their result, so a caller can show it and stop it by closing it."""

from collections.abc import Callable, Generator, Iterable
from concurrent.futures import ThreadPoolExecutor, wait
from contextlib import AbstractContextManager, closing, suppress
from contextvars import copy_context
from threading import Event

from expression import Error, Ok
from expression.collections import seq

from rasm.records.faults import Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def _answering[Y, S, T](steps: Generator[Y, S, T], answer: list[T], /) -> Generator[Y, S]:
    """Yields what an operation yields, and puts what it returns into a list, which stays empty where it is closed before its end."""
    answer.append((yield from steps))


# --- [COMBINATORS]


def portion[T](steps: Generator[float, None, T], /, *, start: float, share: float, stopped: Callable[[T], object] | None = None) -> Generator[float, None, T]:
    """Runs one operation inside a longer one that has done `start` of its work, of which the operation is `share`.

    `stopped` takes what an operation closed before its end leaves, where it returns anything then.

    Returns:
        What the operation returns.

    Yields:
        Share of the longer operation done.
    """
    answer = list[T]()
    with closing(_answering(steps, answer)) as running:
        try:
            for done in running:
                yield start + share * done
        finally:
            if stopped is not None and not answer and (left := steps.close()) is not None:
                stopped(left)
    return answer[0]


def continued[A, B, Y, S](outcome: Outcome[A], then: Callable[[A], Generator[Y, S, Outcome[B]]], /) -> Generator[Y, S, Outcome[B]]:
    """Runs an operation over a value that is there already.

    Returns:
        What the operation returns, or the faults in place of the value.

    Yields:
        What the operation yields.
    """
    match outcome:
        case Ok(value):
            return (yield from then(value))
        case Error():
            return outcome


def each[A, B, Y, S](items: Iterable[A], run: Callable[[A], Generator[Y, S, Outcome[B]]], /) -> Generator[Y, S, Outcome[tuple[B, ...]]]:
    """Runs an operation over one item after another, up to the first fault.

    Returns:
        What it returned for each item, or the faults of the one that stopped it.

    Yields:
        What each operation yields.
    """
    held: list[B] = []
    for item in items:
        outcome = yield from run(item)
        if isinstance(outcome, Error):
            return outcome
        held.append(outcome.ok)
    return Ok(tuple(held))


def chained[A, B](steps: Generator[float, None, Outcome[A]], then: Callable[[A], Generator[float, None, Outcome[B]]], /, *, share: float) -> Generator[float, None, Outcome[B]]:
    """Runs an operation that takes `share` of the time, then the one that goes on with its value.

    Returns:
        What the second returns, or the faults of the first.

    Yields:
        Share of both done.
    """
    first = yield from portion(steps, start=0.0, share=share)
    return (yield from continued(first, lambda value: portion(then(value), start=share, share=1.0 - share)))


# --- [RUNNERS]


def replied[Y, S, T, Z](steps: Generator[Y, S, T], reply: Callable[[Y], Generator[Z, None, S]], answer: list[T], /) -> Generator[Z]:
    """Runs an operation that asks for something at each step, and goes on with what `reply` returns for it.

    What the operation returns goes into the list, which stays empty where it is closed before its end.

    Yields:
        What each reply yields.
    """
    with closing(_answering(steps, answer)) as running, suppress(StopIteration):
        asked = next(running)
        while True:
            asked = running.send((yield from reply(asked)))


def within[Y, S, R](place: Callable[[], AbstractContextManager[object]], steps: Generator[Y, S, R], /) -> Generator[Y, S, R]:
    """Runs every step of an operation in a context entered for that step, for one that cannot stay open while others run, as Blender's `temp_override` cannot.

    Returns:
        What the operation returns.

    Yields:
        What the operation yields.

    Raises:
        GeneratorExit: When closed, once the operation has closed in its context too.
    """
    answer = list[R]()
    running = _answering(steps, answer)
    try:
        with suppress(StopIteration):
            with place():
                asked = next(running)
            while True:
                sent = yield asked
                with place():
                    asked = running.send(sent)
    except GeneratorExit:
        with place():
            running.close()
        raise
    return answer[0]


def threaded[T](steps: Generator[float, None, T], /, *, stopped: Callable[[T], object] | None = None, interval: float = 1 / 60) -> Generator[float, None, T]:
    """Runs an operation on a thread of its own, so an interface that takes these steps goes on through one of the operation that lasts seconds.

    The operation may touch nothing that belongs to the thread it is asked from, as the data of a host does.
    Closing waits for the step it is in, and hands `stopped` what it leaves.

    Returns:
        What the operation returns.

    Yields:
        Share of the operation done, after waiting at most `interval` seconds for its end.
    """
    answer, progress, halted, ended = list[T](), 0.0, Event(), False

    def taken() -> None:
        nonlocal progress
        for share in _answering(steps, answer):
            progress = share
            if halted.is_set():
                if (left := steps.close()) is not None:
                    answer.append(left)
                return

    with ThreadPoolExecutor(max_workers=1) as pool:
        running = pool.submit(copy_context().run, taken)
        try:
            while not wait((running,), interval).done:
                yield progress
            ended = True
        finally:
            halted.set()
            running.result()
            if stopped is not None and not ended:
                seq.iter(stopped)(answer)
    return answer[0]


def run_steps[T](steps: Generator[float, None, T], /) -> T:
    """Runs an operation to its end without stopping between its steps."""
    answer = list[T]()
    for _ in _answering(steps, answer):
        pass
    return answer[0]


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["chained", "continued", "each", "portion", "replied", "run_steps", "threaded", "within"]
