'''
Repair ownership of remote AppDaemon log files.

This script connects to the configured NUC host and executes a recursive
chown in the AppDaemon log directory so container and host processes can read
and write logs with the expected user/group permissions.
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
import getpass

from script_util import connect_ssh, get_credentials, load_secrets

# =============================================================================
# =============================================================================
# EXECUTION
# =============================================================================
def main() -> int:
  '''Fix ownership of files in the remote Julia application log directory.'''
  _user, _host, pwd, remote_root = get_credentials()
  secrets = load_secrets()
  owner = str(secrets.get('log_owner', '')).strip()
  group = str(secrets.get('log_group', '')).strip()
  if not remote_root or not owner or not group:
    print('ERROR: missing nuc_root, log_owner, or log_group in secrets.toml')
    return 1
  remote_logs_dir = posixpath.join(remote_root.rstrip('/'), 'log')
  client = None
  try:
    client = connect_ssh()
    command = (
      f'sudo -S -p "" chown -R '
      f'{shlex.quote(owner)}:{shlex.quote(group)} {shlex.quote(remote_logs_dir)}'
    )
    stdin, stdout, stderr = client.exec_command(command)
    sudo_password = pwd or getpass.getpass('Sudo password: ')
    stdin.write(f'{sudo_password}\n')
    stdin.flush()
    stdin.channel.shutdown_write()
    exit_code = stdout.channel.recv_exit_status()
    out = stdout.read().decode('utf-8', errors='replace').strip()
    err = stderr.read().decode('utf-8', errors='replace').strip()
    if out:
      print(out)
    if err:
      print(err)
    if exit_code != 0:
      print('FAILED: log ownership update did not complete successfully.')
      return 1
    print(f'SUCCESS: ownership updated for {remote_logs_dir}')
    return 0
  except Exception as exc:  # pylint: disable=broad-except
    print(f'ERROR: failed to fix remote log ownership: {exc}')
    return 1
  finally:
    if client is not None:
      client.close()

# =============================================================================
# ENTRY POINT
# =============================================================================
if __name__ == '__main__':
  raise SystemExit(main())
