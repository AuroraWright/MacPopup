# manual-driver.py, for manual.test.js: plays MacPopupHooks.exe in Windows against the real Mac helper in manual mode
# (port 47110, the token in $RUN/HooksData/vm-token): a connection from 127.0.0.1 is refused even with the token
# (only private networks may connect); one from this Mac's address on a private network that's too old (no protocol)
# is asked to quit and refused; one of protocol 1 is taken and answers the process list; once the page saved the
# Windows helper ($RUN/export.zip), checks the zip; then quits as from the tray icon.
import ipaddress, json, os, re, socket, subprocess, sys, time, zipfile
sys.dont_write_bytecode = True  # (no __pycache__ in the repo)
sys.path.insert(0, os.environ['HARNESS'] + '/tools')
from driver import RUN, check, equal, log

PORT = 47110


def wait_for(what, find, timeout=30):
    end = time.time() + timeout
    while time.time() < end:
        value = find()
        if value:
            return value
        time.sleep(0.2)
    check(False, f'timed out waiting for {what}')
    sys.exit(0)


def token():
    try:
        with open(os.path.join(RUN, 'HooksData', 'vm-token')) as f:
            return f.read().strip() or None
    except OSError:
        return None


def connect(address):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind((address, 0))
    s.settimeout(5)
    s.connect((address, PORT))
    return s


def hello(s, secret, protocol=1):
    greeting = {'hello': 'MacPopupHooks', 'token': secret, 'version': 'test', 'address': s.getsockname()[0]}
    if protocol is not None:
        greeting['protocol'] = protocol
    s.sendall((json.dumps(greeting) + '\n').encode())


def closed(s, timeout=5):
    """Whether the other end closed the connection within timeout s."""
    s.settimeout(timeout)
    try:
        return s.recv(4096) == b''
    except (socket.timeout, TimeoutError):
        return False
    except OSError:
        return True


secret = wait_for("the helper's VM token", token)


def listening():
    try:
        connect('127.0.0.1').close()
        return True
    except OSError:
        return False


wait_for('the helper listening on port 47110', listening)


def page_said(text):
    try:
        with open(os.path.join(RUN, 'app.log'), errors='replace') as f:
            return text in f.read()
    except OSError:
        return False


# (Before connecting: the page checks the state while the helper waits.)
wait_for('the page to see the helper waiting', lambda: page_said('TEST ok it waits for the helper opened in Windows'))

local = connect('127.0.0.1')
hello(local, secret)
check(closed(local), 'a connection from 127.0.0.1 is refused, token or not')
local.close()

addresses = [a for a in re.findall(r'inet (\d+\.\d+\.\d+\.\d+)', subprocess.run(['ifconfig'], capture_output=True, text=True).stdout)
             if ipaddress.ip_address(a).is_private and not ipaddress.ip_address(a).is_loopback]
if not check(bool(addresses), f'this Mac has an address on a private network ({addresses})'):
    sys.exit(0)
old = connect(addresses[0])
hello(old, secret, None)
old.settimeout(5)
try:
    answer = old.recv(4096)
except OSError:
    answer = b''
equal(json.loads(answer.split(b'\n')[0] or b'{}'), {'cmd': 'quit'}, 'a helper too old (no protocol) is asked to quit')
check(closed(old), 'and refused')
old.close()
log('DRIVER old refused')
wait_for('the page to see it refused', lambda: page_said('TEST ok the setup fails for a helper too old'))

windows = connect(addresses[0])
hello(windows, secret)
log('DRIVER connected')
windows.settimeout(10)
pending = b''
while b'\n' not in pending:
    data = windows.recv(4096)
    if not data:
        break
    pending += data
command = json.loads(pending.split(b'\n')[0] or b'{}')
equal(command, {'cmd': 'processes'}, 'the helper asks for the process list once connected')
windows.sendall((json.dumps({'event': 'processes', 'processes': [
    {'pid': 7240, 'name': 'Game.exe', 'path': 'C:\\Games\\Game.exe', 'arch': 'x86', 'titles': ['STEINS;GATE']}]}) + '\n').encode())

archive = os.path.join(RUN, 'export.zip')
wait_for('the saved Windows helper (export.zip)', lambda: os.path.exists(archive), 60)
time.sleep(1)
with zipfile.ZipFile(archive) as z:
    names = z.namelist()
    check('MacPopupHooks/MacPopupHooks.exe' in names and 'MacPopupHooks/LunaHost64.dll' in names,
          'the zip has the MacPopupHooks folder with the helper and LunaHook')
    check(not any(os.path.basename(n).startswith('._') for n in names), 'no macOS metadata (._ files) in the zip')
    config = json.loads(z.read('MacPopupHooks/MacPopupHooks.json'))
    check(config.get('token') == secret, "its MacPopupHooks.json has the VM's token")
    equal(config.get('port'), PORT, 'and the port')
    check(addresses[0] in config.get('mac', []), f"and this Mac's addresses ({len(config.get('mac', []))})")
log('DRIVER zip checked')

windows.sendall(b'{"event": "quitInWindows"}\n')
time.sleep(0.5)
windows.close()
log('DRIVER quit')
time.sleep(3)
