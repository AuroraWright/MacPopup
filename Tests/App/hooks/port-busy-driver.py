# port-busy-driver.py, for port-busy.test.js: holds port 47110 (the helper's for Windows) while the test runs.
import os, socket, sys, time
sys.dont_write_bytecode = True  # (no __pycache__ in the repo)
sys.path.insert(0, os.environ['HARNESS'] + '/tools')
from driver import log, logged

held = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
# (Past the earlier tests' connections on the port still closing, as the helper's own listener is: not past a listener.)
held.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
held.bind(('0.0.0.0', 47110))
held.listen()
log('DRIVER holding')
logged('done', timeout=50)
held.close()
