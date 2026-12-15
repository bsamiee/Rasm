"""Reconciles a declared font set from its originals with rasm-typography: per-face change detection, worker processes, fontspector and OTS checks, approvals, publication, and the `foundry` command."""

lazy from ._builds import Action, Built, performed, publish, Report
lazy from ._cli import app

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Action", "Built", "Report", "app", "performed", "publish"]
