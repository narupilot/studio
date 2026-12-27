import subprocess
import sys

def check(mode, count):
    print('Test', mode, count, flush=True)
    try:
        subprocess.run([sys.argv[1], mode, str(count)], check=True, timeout=6)
    except subprocess.CalledProcessError as error:
        print('error', error, flush=True)
        return False
    except subprocess.TimeoutExpired:
        print('timed out', mode, count, flush=True)
        return False
    return True

checks = [('default', 1), ('hold', 1), ('default', 3), ('thread', 3), ('share', 3), ('discard', 3), ('cpu', 3)]
if not all([check(*pair) for pair in checks]):
    sys.exit(1)
