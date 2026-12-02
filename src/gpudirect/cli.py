"""Console-script entry points: exec the bash scripts shipped in the package.

GPUDIRECT_PY tells the scripts to run the gpudirect helpers with this venv's python (which has the
package), so an installed copy never uses the system python3.
"""

import os
import sys
from pathlib import Path

PKG = Path(__file__).resolve().parent
SH = PKG / "sh"


def _env() -> None:
    # This venv's python already has the package: the scripts add nothing to its sys.path
    os.environ["GPUDIRECT_PY"] = sys.executable
    os.environ["GPUDIRECT_SRC"] = ""


def _script(rel: str) -> Path:
    """The bundled script; in an editable install (uv run in the clone) the repo's own copy."""
    for base in (SH, PKG.parent.parent):
        if (base / rel).is_file():
            return base / rel
    sys.exit("%s is missing from this installation" % rel)


def _exec(rel: str) -> None:
    script = _script(rel)
    _env()
    os.execvp("bash", ["bash", str(script), *sys.argv[1:]])


def gdcheck() -> None:
    _exec("gdcheck.sh")


def install_deps() -> None:
    _exec("install-deps.sh")


def peermem_check() -> None:
    _exec("tools/peermem-check.sh")


def esxi_gdcheck() -> None:
    _env()
    os.execvp("sh", ["sh", str(_script("tools/esxi-gdcheck.sh")), *sys.argv[1:]])


def gdr_perftest_2node() -> None:
    _exec("tools/gdr-perftest-2node.sh")


def gdr_vm_test() -> None:
    _exec("tools/gdr-vm-test.sh")


def gds_bench() -> None:
    _exec("tools/gds-bench.sh")
