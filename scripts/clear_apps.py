'''
Clear the remote HASSapps_JL base and project directory over SSH.

This script connects to the configured NUC host, runs a privileged remove
command for all entries inside the remote project folder, and reports the command
result to stdout/stderr for operational use.
'''

# =============================================================================
# PYLINT DIRECTIVES
# =============================================================================

# =============================================================================
# IMPORTS
# =============================================================================
from __future__ import annotations
import posixpath
import shlex
import sys
#
from script_util import connect_ssh, get_credentials

# =============================================================================
# GLOBALS
# =============================================================================

def _clear_directory(client, directory: str, password: str | None) -> tuple[int, str, str]:
  '''Remove directory contents while preserving the directory itself.'''
  command = (
    f"sudo -S -p \"\" find {shlex.quote(directory)} "
    '-mindepth 1 -maxdepth 1 -exec rm -rf -- {} +'
  )
  stdin, stdout, stderr = client.exec_command(command)
  stdin.write(f'{password or ""}\n')
  stdin.flush()
  stdin.channel.shutdown_write()
  exit_code = stdout.channel.recv_exit_status()
  out = stdout.read().decode('utf-8', errors='replace').strip()
  err = stderr.read().decode('utf-8', errors='replace').strip()
  return exit_code, out, err

# =============================================================================
# EXECUTION
# =============================================================================
def main() -> int:
  '''Clear remote Julia base and project directories.'''
  if '--yes' not in sys.argv[1:]:
    print('Refusing to delete remote files without --yes.')
    print('Usage: clear_apps.py --yes')
    return 2
  _user, _host, pwd, remote_root = get_credentials()
  if not remote_root:
    print('ERROR: missing nuc_root in secrets.toml')
    return 1
  client = None
  try:
    client = connect_ssh()
    for name in ('project', 'base'):
      directory = posixpath.join(remote_root.rstrip('/'), name)
      exit_code, out, err = _clear_directory(client, directory, pwd)
      if out:
        print(out)
      if err:
        print(err)
      if exit_code != 0:
        print(f'FAILED: {directory} was not cleared successfully.')
        return 1
      print(f'SUCCESS: cleared all contents of {directory}')
    return 0
  except Exception as exc:  # pylint: disable=broad-except
    print(f'ERROR: failed to clear remote project or base directory: {exc}')
    return 1
  finally:
    if client is not None:
      client.close()

# =============================================================================
# ENTRY POINT
# =============================================================================
if __name__ == '__main__':
  raise SystemExit(main())
