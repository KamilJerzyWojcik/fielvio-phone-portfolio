"""Canonical source layout for mobile build tools; independent of working directory."""
from pathlib import Path

MOBILE_ROOT = Path(__file__).resolve().parents[1]
REPOSITORY_ROOT = MOBILE_ROOT.parent
SHARED_ROOT = REPOSITORY_ROOT / "vendor" / "mobile-core"
SHARED_SOURCE_ROOT = SHARED_ROOT / "src"
