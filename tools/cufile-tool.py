#!/usr/bin/env python3
"""cufile-tool.py show|strict|compat|set <cufile.json> ...: parse / edit cufile.json (allows // comments).

Kept for compatibility: the code is gpudirect.cufile (python3 -m gpudirect.cufile, from src/).
"""

import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src"))

from gpudirect.cufile import main

if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
