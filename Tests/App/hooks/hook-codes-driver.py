# hook-codes-driver.py, for hook-codes.test.js: plays MacPopupHooks.exe in Windows against the real Mac helper in
# manual mode (port 47110, the token in $RUN/HooksData/vm-token), with LunaHost's events for Game.exe (pid 7240): a
# hook code inserted gives hookInserted at 689508 and two threads there with a line each; removeHookCode must come for
# the code (then its threads are removed, as LunaHost says), and games.json must keep neither the code nor the selected
# threads.
import ipaddress, json, os, re, socket, subprocess, sys, time
sys.dont_write_bytecode = True  # (no __pycache__ in the repo)
sys.path.insert(0, os.environ['HARNESS'] + '/tools')
from driver import RUN, check, equal, log

PORT = 47110
PID = 7240
CODE = 'HV-24:-6C@A8564:phantom.exe'
PATH = 'C:\\Games\\Game.exe'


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


secret = wait_for("the helper's VM token", token)
addresses = [a for a in re.findall(r'inet (\d+\.\d+\.\d+\.\d+)', subprocess.run(['ifconfig'], capture_output=True, text=True).stdout)
             if ipaddress.ip_address(a).is_private and not ipaddress.ip_address(a).is_loopback]
if not check(bool(addresses), 'this Mac has an address on a private network'):
    sys.exit(0)


def listening():
    try:
        connect(addresses[0]).close()
        return True
    except OSError:
        return False


wait_for('the helper listening on port 47110', listening)
windows = connect(addresses[0])
windows.sendall((json.dumps({'hello': 'MacPopupHooks', 'token': secret, 'protocol': 1, 'version': 'test', 'address': addresses[0]}) + '\n').encode())
windows.settimeout(60)


def send(event):
    windows.sendall((json.dumps(event) + '\n').encode())


def thread(event, ctx2, **more):
    return {'event': event, 'hc': CODE, 'hn': 'UserHook1', 'tp': [PID, '689508', str(0x9c320), str(ctx2)], **more}


def games_entry():
    try:
        with open(os.path.join(RUN, 'HooksData', 'games.json')) as f:
            return json.load(f).get(PATH)
    except (OSError, ValueError):
        return None


pending = b''
removed = False
while not removed:
    data = windows.recv(4096)
    if not data:
        check(False, 'the helper stayed connected')
        sys.exit(0)
    pending += data
    while b'\n' in pending:
        line, pending = pending.split(b'\n', 1)
        command = json.loads(line or b'{}')
        name = command.get('cmd')
        if name == 'processes':
            send({'event': 'processes', 'processes': [{'pid': PID, 'name': 'Game.exe', 'path': PATH, 'bits': 64, 'arch': 'x64', 'titles': ['Game']}]})
        elif name == 'luna':
            send({'event': 'connect', 'pid': PID})
        elif name == 'insertHookCode':
            equal([command.get('pid'), command.get('code')], [PID, CODE], 'the hook code is inserted in the game')
            check(CODE in (games_entry() or {}).get('hookCodes', []), 'and kept for it in games.json')
            send({'event': 'hookInserted', 'pid': PID, 'address': '689508', 'hc': CODE})
            send(thread('thread', 0x30, embedable=False))
            send(thread('output', 0x30, text='……逃げないと、殺される'))
            send(thread('thread', 0x31, embedable=False))
            send(thread('output', 0x31, text='追ってくる……'))
        elif name == 'removeHookCode':
            equal([command.get('pid'), command.get('code')], [PID, CODE], 'removeHookCode is for the game and the code')
            log('DRIVER removeHookCode')
            send({'event': 'hookCodeRemoved', 'pid': PID, 'code': CODE, 'hooks': 1})
            send(thread('threadRemoved', 0x30))
            send(thread('threadRemoved', 0x31))
            removed = True

entry = wait_for('games.json without the hook code', lambda: (lambda e: e is not None and not e.get('hookCodes') and e)(games_entry()), 10)
equal([entry.get('hookCodes'), entry.get('threads')], [[], []], "games.json keeps neither the code nor its selected threads")
log('DRIVER games.json checked')
time.sleep(5)
windows.close()
