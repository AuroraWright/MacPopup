# helper-check-driver.py, for helper-check.test.js: changes the hooks package's helper when the page asks ("TEST
# driver: <step>" in app.log): "restore" puts back the helper the setup took away ($RUN/held-helper), "unsigned"
# replaces it with a copy without its signature. Each through a new file moved into place, as a new package would be.
import os, shutil, subprocess, sys
sys.dont_write_bytecode = True  # (no __pycache__ in the repo)
sys.path.insert(0, os.environ['HARNESS'] + '/tools')
from driver import RUN, log, logged

HELPER = os.path.join(RUN, 'Hooks', 'macpopup-hooks')
NEW = os.path.join(RUN, 'new-helper')

if logged('driver: restore', timeout=40):
    shutil.copy2(os.path.join(RUN, 'held-helper'), NEW)
    os.replace(NEW, HELPER)
    log('DRIVER restored')
if logged('driver: unsigned', timeout=40):
    shutil.copy2(HELPER, NEW)
    subprocess.run(['codesign', '--remove-signature', NEW], check=True)
    os.replace(NEW, HELPER)
    log('DRIVER unsigned')
