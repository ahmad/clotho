#!/bin/sh
# Starts a throwaway sshd on 127.0.0.1:2222 for ClothoTests/SSHIntegrationTests. It runs as you, uses
# only files in /tmp/clotho-ios-sshtest, and changes nothing on the system. `stop` ends it.
# Everything run over it gets a fixed PATH (the system's own directories) and SHELL=/tmp/clotho-ios-sshtest/safe-shell,
# a shell that reads no rc files: the clothod the app installs over this sshd starts its panes with `$SHELL -l`,
# and the account's own login shell would put ~/.local/bin and Homebrew, so real agent CLIs, back on PATH (see
# build.sh). The script checks that SHELL arrives and exits 1 if it doesn't.
set -e
D=/tmp/clotho-ios-sshtest
if [ "${1:-}" = stop ]; then kill "$(cat $D/sshd.pid)" 2>/dev/null || true; exit 0; fi
mkdir -p $D && cd $D
[ -f host_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -f host_ed25519 -C clotho-ios-test-host
[ -f client ] || ssh-keygen -q -t ed25519 -N '' -f client -C clotho-ios-dev-test
cp client.pub authorized_keys && chmod 600 authorized_keys
SAFE_PATH=/usr/bin:/bin:/usr/sbin:/sbin
# Written under another name first, so nothing ever runs a file that is open for writing.
printf '#!/bin/sh\n# Clotho test shell: a fixed PATH, no rc files.\nPATH=%s\nexport PATH\nunset ENV BASH_ENV\nexec /bin/sh\n' \
  $SAFE_PATH > safe-shell.new
chmod 755 safe-shell.new && mv -f safe-shell.new safe-shell
printf 'Port 2222\nListenAddress 127.0.0.1\nHostKey %s/host_ed25519\nAuthorizedKeysFile %s/authorized_keys\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nUsePAM no\nStrictModes no\nPidFile %s/sshd.pid\nSetEnv SHELL=%s/safe-shell PATH=%s\n' \
  $D $D $D $D $SAFE_PATH > sshd_config.new
running() { [ -f sshd.pid ] && kill -0 "$(cat sshd.pid)" 2>/dev/null; }
# An sshd of ours that runs with another config (one from before SetEnv) is restarted: it reads its config once.
if running && ! cmp -s sshd_config.new sshd_config; then
  kill "$(cat sshd.pid)" 2>/dev/null || true
  i=0
  while running && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  if running; then echo "error: the old test sshd ($(cat sshd.pid)) did not stop" >&2; exit 1; fi
fi
mv -f sshd_config.new sshd_config
running || /usr/sbin/sshd -f $D/sshd_config -E $D/sshd.log
whoami | tr -d '\n' > user
# The raw Ed25519 seed of the client key, which the test loads into the simulator's Keychain.
python3 - <<'PY'
import base64, struct
lines = open('/tmp/clotho-ios-sshtest/client').read().split('\n')
b = base64.b64decode(''.join(l for l in lines if l and not l.startswith('---')))
def rd(b, o):
    n = struct.unpack('>I', b[o:o + 4])[0]; return b[o + 4:o + 4 + n], o + 4 + n
o = len(b'openssh-key-v1\0')
_, o = rd(b, o); _, o = rd(b, o); _, o = rd(b, o); o += 4; _, o = rd(b, o); priv, o = rd(b, o)
p = 8; _, p = rd(priv, p); _, p = rd(priv, p); sk, p = rd(priv, p)
open('/tmp/clotho-ios-sshtest/seed.hex', 'w').write(sk[:32].hex())
PY
# Verify, don't assume: a command run over this sshd must see the safe shell as SHELL.
i=0
while :; do
  got=$(ssh -F /dev/null -p 2222 -i $D/client -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 "$(cat user)@127.0.0.1" 'echo $SHELL' \
    2>&1 </dev/null) || true
  [ "$got" = $D/safe-shell ] && break
  i=$((i + 1))
  if [ $i -ge 5 ]; then
    echo "error: over the test sshd SHELL is \"$got\", not $D/safe-shell: a daemon installed over it could start real agent CLIs" >&2
    exit 1
  fi
  sleep 0.5
done
echo "sshd on 127.0.0.1:2222 ($D), SHELL $D/safe-shell, PATH $SAFE_PATH"
