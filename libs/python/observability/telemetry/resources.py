"""What each exported signal says about its service, process, runtime, operating system, and host."""

from functools import cache
from importlib.metadata import entry_points
import os

from opentelemetry.sdk.resources import get_aggregated_resources, Resource, SERVICE_NAME, SERVICE_VERSION

# --- [OPERATIONS] -----------------------------------------------------------------------


def service_resource(service: str, version: str, /) -> Resource:
    """Returns the resource of a service's signals, detected once per process.

    The name and version given win over `OTEL_SERVICE_NAME` and `OTEL_RESOURCE_ATTRIBUTES`.
    Other attributes of those variables, and of the detectors `OTEL_EXPERIMENTAL_RESOURCE_DETECTORS` names, win over what the SDK's own detectors read.
    """
    return _detected(os.getpid(), service, version)


@cache
def _detected(_pid: int, service: str, version: str, /) -> Resource:
    detectors = tuple(point.load()() for point in entry_points(group="opentelemetry_resource_detector") if point.name in {"host", "os", "process"})
    return get_aggregated_resources(detectors, Resource.get_empty()).merge(Resource.create({SERVICE_NAME: service, SERVICE_VERSION: version}))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
