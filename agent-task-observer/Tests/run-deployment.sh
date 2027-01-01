#!/usr/bin/env bash
# All builds, swaps, interrupted processes, approvals and Web requests belong to this disposable tree.
set -euo pipefail
umask 077
SRC=$(cd "$(dirname "$0")/.." && pwd -P)

# Check the real preference outside the lab, even on failure. Never restore over a user edit.
read_web_mode() {
    /usr/bin/osascript -l JavaScript -e 'ObjC.import("Foundation");
        const prefs = $.NSUserDefaults.alloc.initWithSuiteName("com.local.AgentTaskObserver");
        JSON.stringify(ObjC.unwrap(prefs.stringForKey("AgentTaskObserver.webAccessMode")) || null)'
}
mode_before=$(read_web_mode)
check_web_mode() {
    local after
    after=$(read_web_mode) || exit 1
    if [[ "$after" != "$mode_before" ]]; then
        echo 'FAIL AgentTaskObserver web access mode changed during deployment tests' >&2
        exit 1
    fi
    echo 'PASS installed web access mode unchanged'
}
trap check_web_mode EXIT

(
export ATO_LAB=$(mktemp -d /private/tmp/ato-safe.XXXXXXXX)
[[ "$ATO_LAB" == /private/tmp/ato-safe.???????? ]] || exit 2
printf 'Test root: %s\n' "$ATO_LAB"
mkdir -p "$ATO_LAB"/{home,tmp,Applications,src/Tests}
export HOME="$ATO_LAB/home" CFFIXED_USER_HOME="$ATO_LAB/home" TMPDIR="$ATO_LAB/tmp/"
ATO_PORT=$(/usr/bin/python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
export ATO_PORT
[[ $ATO_PORT -gt 20000 ]] || exit 2
printf '%s\n' "$ATO_PORT" > "$ATO_LAB/port"
cd "$ATO_LAB/src"
cp -p "$SRC/"{*.swift,*.png,web.html,build.sh,deploy.py} .
cp -p "$SRC/Tests/"{*.swift,*.py,*.mjs} Tests/
cp -Rp "$SRC/Clients" Clients
/usr/bin/python3 -I -B - <<'PY'
import sys,shutil
from pathlib import Path
sys.path.insert(0,str(Path.cwd()))
import deploy
assert deploy.LAB and deploy.HOME==deploy.base/'home'
for src,dest in deploy.CLIENTS.items():
    target=deploy.HOME/dest
    target.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
    shutil.copy2(Path('Clients')/src,target)
PY
if grep -Eq 'INSTALL_APP|/Applications/|rm -rf .*BUILD_APP' build.sh; then exit 3; fi
bash build.sh
test ! -e "$ATO_LAB/Applications/AgentTaskObserver.app"
cp -Rp .build.*/AgentTaskObserver.app "$ATO_LAB/template"
/usr/bin/python3 -I -B - <<'PY'
from pathlib import Path
p=Path('AppMain.swift').read_text()
assert p.count('@main\nstruct AgentTaskObserverEntry')==1
Path('../Entry.swift').write_text(p.replace('@main\nstruct AgentTaskObserverEntry','struct AgentTaskObserverEntry'))
PY
swiftc -parse-as-library -framework AppKit -framework SwiftUI -framework Security -framework Network \
  ../Entry.swift Tests/DeployFixture.swift DataCollector.swift CodexRecovery.swift PanelUI.swift GitWorkspace.swift TaskCenter.swift WorkspaceDetail.swift PermissionBridge.swift WebServer.swift PinnedSessionsStore.swift WorkReview.swift ReviewHistory.swift ReviewModels.swift -o ../Fixture
swiftc -parse-as-library DataCollector.swift CodexRecovery.swift PermissionBridge.swift PinnedSessionsStore.swift Tests/CollectorTests.swift -lsqlite3 -o ../tests
../tests
node --test Tests/web-history.test.mjs Tests/web-pinning.test.mjs Tests/web-pairing.test.mjs Tests/web-model.test.mjs Tests/web-new-session.test.mjs
/usr/bin/python3 -I -B -u Tests/deployment.py smoke
/usr/bin/python3 -I -B -u Tests/deployment.py all
/usr/bin/python3 -I -B -u Tests/deployment.py isolated-clients
../Fixture --check-listener
cd "$SRC"
/usr/bin/python3 -I -B - <<'PY'
import os,shutil,subprocess
from pathlib import Path
root=Path(os.environ['ATO_LAB']); assert root.parent==Path('/private/tmp') and root.name.startswith('ato-safe.')
assert root.is_dir() and not root.is_symlink() and root.stat().st_uid==os.getuid() and (root/'Fixture').exists()
assert str(root) not in subprocess.check_output(['ps','-ww','-axo','comm='],text=True)
shutil.rmtree(root)
print('PASS isolated fixture cleanup')
PY
)
