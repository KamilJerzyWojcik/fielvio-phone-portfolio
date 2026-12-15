"""Shared exclusive lock and private atomic JSON writes for local settings."""
from contextlib import contextmanager
import fcntl
import json
import os
import tempfile


@contextmanager
def settings_lock(path):
    if path.parent.is_symlink():
        raise ValueError('Settings directory is a symlink')
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(path.with_suffix('.lock'), os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        yield
    finally:
        fcntl.flock(descriptor, fcntl.LOCK_UN)
        os.close(descriptor)


def write_settings_json(path, values):
    if path.is_symlink():
        raise ValueError('Settings file is a symlink')
    descriptor, temporary = tempfile.mkstemp(prefix='.' + path.stem + '-', dir=path.parent)
    try:
        with os.fdopen(descriptor, 'w', encoding='utf-8') as output:
            json.dump(values, output, ensure_ascii=False, allow_nan=False, indent=2)
            output.write('\n')
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
