"""MaterialX graph evaluation errors."""

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialXError(ValueError):
    """MaterialX operation, operand or connection outside the supported graph."""


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialXError"]
