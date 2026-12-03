import os
import sys
import time
from pathlib import Path

root = Path(sys.argv[1])
state = root / '.validation/lab2/state'
metadata = root / '.validation/orca-profile/orca-runtime.json'
hidden = metadata.with_name('orca-runtime.test-outage')
done = root / '.validation/lab2/late-ack.done'
ready = root / '.validation/lab2/outage-watch.ready'
ready.touch()
deadline = time.monotonic() + 90
moved = False
try:
    while time.monotonic() < deadline:
        if (state / '.fm-lease-command.lock').exists():
            os.rename(metadata, hidden)
            moved = True
            (root / '.validation/lab2/outage.injected').touch()
            print('Injected isolated Orca metadata outage while the transfer lease mutex was held.', flush=True)
            break
        time.sleep(.01)
    if moved:
        while time.monotonic() < deadline and not done.exists():
            time.sleep(.02)
    else:
        print('Outage was not injected: transfer did not reach its lease mutex.', flush=True)
finally:
    if moved:
        os.rename(hidden, metadata)
        print('Restored isolated Orca metadata.', flush=True)
