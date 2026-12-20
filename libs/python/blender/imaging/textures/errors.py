"""MaterialX graph evaluation errors."""

# --- [ERRORS] ---------------------------------------------------------------------------


class MaterialXError(ValueError):
    """MaterialX operation, operand or connection outside the supported graph."""


__all__ = ["MaterialXError"]
