"""The `colour` package, loaded with the print options of the host's NumPy kept, which its import sets to those of NumPy 1.13."""

import numpy

with numpy.printoptions():
    import colour

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["colour"]
