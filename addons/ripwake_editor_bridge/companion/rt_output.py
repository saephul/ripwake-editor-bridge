"""Small helpers every tool shares for what it prints. No tool-specific text here."""
from __future__ import annotations

import sys


def safe_output() -> None:
    """Let print() survive a character the output's encoding lacks: it is written as \\uXXXX.

    When a tool's output goes to a pipe on Windows, Python uses the system code page (often
    cp1252), and one arrow or emoji in an issue title or a note raised UnicodeEncodeError.
    The encoding itself is left as it is, so whoever reads the pipe is not surprised.
    """
    for stream in (sys.stdout, sys.stderr):
        reconfigure = getattr(stream, "reconfigure", None)  # tests replace the streams with StringIO
        if reconfigure is not None:
            reconfigure(errors="backslashreplace")


def report_skipped(tool: str, skipped: list[str], strict: bool) -> bool:
    """Name on stderr what a tool could not read in its input, then how many. True when --strict refuses it."""
    for what in skipped:
        print(f"{tool}: warning: {what}", file=sys.stderr)
    if skipped or strict:
        end = "; nothing was written (--strict)" if skipped and strict else ""
        print(f"{tool}: {len(skipped)} skipped because this tool could not read or follow them{end}", file=sys.stderr)
    return bool(skipped) and strict
