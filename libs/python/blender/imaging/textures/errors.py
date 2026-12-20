"""MaterialX graph evaluation errors."""

# --- [ERRORS] ---------------------------------------------------------------------------


class MaterialXError(ValueError):
    """MaterialX operation, operand or connection outside the supported graph."""


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialXError"]
