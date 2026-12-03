import os
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1])
child = subprocess.Popen(['/opt/homebrew/bin/codex', 'app-server', '--listen', 'ws://127.0.0.1:' + sys.argv[2], '--managed-daemon'], start_new_session=True)
(root / '.validation/shared-app-server.pid').write_text(str(child.pid) + '\n')
raise SystemExit(child.wait())
