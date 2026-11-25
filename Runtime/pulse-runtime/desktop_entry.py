"""Packaged Pulse observes only backends launched by the desktop collector's app."""
import os
from pathlib import Path
import subprocess
import sys

import desktop_native_v3 as observer


def _owned_by_desktop(app_pid_text, app_birth):
    if (not app_birth or not app_pid_text or len(app_pid_text) > 10
            or not app_pid_text.isascii() or not app_pid_text.isdecimal()):
        return False
    app_pid = int(app_pid_text)
    ppid = os.getppid()
    try:
        if ppid == app_pid:
            return observer.birth(app_pid) == app_birth
        result = subprocess.run(['/bin/ps', '-p', str(ppid), '-o', 'pid=,ppid=,comm='],
                                capture_output=True, text=True, timeout=.5,
                                env={**os.environ, 'LC_ALL': 'C'})
        parts = result.stdout.strip().split(None, 2)
        if (result.returncode != 0 or result.stderr.strip() or len(parts) != 3 or
                not parts[0].isdigit() or not parts[1].isdigit() or
                int(parts[0]) != ppid or int(parts[1]) != app_pid):
            return False
        executable = Path(parts[2])
        bundle = executable.parent.parent.parent
        if (not bundle.is_relative_to('/Applications/ChatGPT.app/Contents/Frameworks')
                or '..' in executable.parts or bundle.name != executable.name + '.app'
                or executable != bundle / 'Contents/MacOS' / executable.name):
            return False
        return observer.birth(app_pid) == app_birth
    except (OSError, ValueError, subprocess.SubprocessError):
        return False


def main():
    # Shells and tools inside a chat inherit the desktop exports. Starting a
    # second CLI from there must not enroll that CLI in the desktop's cohort.
    if (not os.environ.get('BAMBOOX_PERMISSION_COHORT') or
            not _owned_by_desktop(os.environ.get('BAMBOOX_PERMISSION_APP_PID'),
                                   os.environ.get('BAMBOOX_PERMISSION_APP_BIRTH'))):
        os.execv(observer.REAL_CLI, [observer.REAL_CLI, *sys.argv[1:]])
    return observer.main()


if __name__ == '__main__':
    sys.exit(main())
