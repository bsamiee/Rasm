"""The `colour` package, loaded without its warning for a missing Matplotlib and with the print options of the host's NumPy kept, which its import sets to those of NumPy 1.13."""

import warnings

import numpy

with numpy.printoptions(), warnings.catch_warnings(action="ignore"):
    import colour

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["colour"]
