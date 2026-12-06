"""The one bash >= 4 resolver for Python test helpers (wv-586cc3, wv-d1b24a).

The libraries under scripts/lib need bash 4 (``${v,,}``, ``mapfile``). A helper
that starts a bare "bash", or fixes PATH to system directories, reaches
macOS's /bin/bash 3.2 on Apple Silicon, where Homebrew's bash lives in
/opt/homebrew/bin: the libraries then source nothing, or misparse.

``modern_bash`` returns a bash >= 4 by absolute path, in the bash guard's
order (scripts/lib/wv-bash-guard.sh): WV_BASH, the caller's PATH, then the
Homebrew and system locations. It raises when there is none, so a missing
bash is an error and never a silent fallback to 3.2. ``system_path`` is a
fixed PATH with that bash's directory first, so the tools installed beside it
(jq, sqlite3 from Homebrew) are found too.
"""
from __future__ import annotations

import functools
import os
import shutil
import subprocess

SYSTEM_DIRS = "/usr/local/bin:/usr/bin:/bin"


@functools.lru_cache(maxsize=None)
def modern_bash() -> str:
    """A bash >= 4 by absolute path; raises when none is found."""
    candidates = [os.environ.get("WV_BASH", ""), shutil.which("bash") or "",
                  "/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/usr/bin/bash", "/bin/bash"]
    for cand in dict.fromkeys(filter(None, candidates)):
        if os.access(cand, os.X_OK):
            ver = subprocess.run([cand, "-c", 'echo "${BASH_VERSINFO[0]}"'],
                                 capture_output=True, text=True, check=False).stdout.strip()
            if ver.isdigit() and int(ver) >= 4:
                return cand
    raise RuntimeError("no bash >= 4 found (set WV_BASH); on macOS /bin/bash is 3.2")


def system_path() -> str:
    """The fixed system PATH with the modern bash's directory first."""
    return os.path.dirname(modern_bash()) + ":" + SYSTEM_DIRS
