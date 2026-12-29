"""Wait for an unrelated OS process to exit without polling.

Usage: await_exit.py PID TIMEOUT_SECONDS
Exits 0 once the process is gone and 1 when the timeout passes first.
"""

import os
import select
import sys

pid = int(sys.argv[1])
timeout = float(sys.argv[2])

try:
    if hasattr(os, "pidfd_open"):
        descriptor = os.pidfd_open(pid)
        ready, _, _ = select.select([descriptor], [], [], timeout)
        sys.exit(0 if ready else 1)

    queue = select.kqueue()
    event = select.kevent(pid, select.KQ_FILTER_PROC, select.KQ_EV_ADD | select.KQ_EV_ONESHOT, select.KQ_NOTE_EXIT)
    sys.exit(0 if queue.control([event], 1, timeout) else 1)
except ProcessLookupError:
    sys.exit(0)
