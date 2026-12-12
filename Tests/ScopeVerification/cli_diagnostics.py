"""Failure-only, nonrecursive diagnostics for the synthetic CLI scenarios."""
import subprocess
import sys


def assert_clean(data, secrets):
    if any(secret and secret.encode() in data for secret in secrets):
        raise RuntimeError("An administration password appeared in observed output or files")


def report_cli_failure(cli, home, site, env, stderr, check_output):
    check_output(stderr.encode())
    print(f"CLI stderr: {stderr.strip()}", file=sys.stderr, flush=True)
    try:
        status = subprocess.run([cli, "--home", home, "redmine", "status", "--site", site, "--json"],
                                env=env, capture_output=True, text=True, timeout=100)
    except subprocess.TimeoutExpired as error:
        partial = (error.stdout or b"") + (error.stderr or b"")
        check_output(partial)
        print(f"redmine status --json timed out after {error.timeout}s: {partial.decode(errors='replace')}",
              file=sys.stderr, flush=True)
        return
    except OSError as error:
        print(f"redmine status --json unavailable (errno {error.errno})", file=sys.stderr, flush=True)
        return
    check_output((status.stdout + status.stderr).encode())
    print(f"redmine status --json (exit {status.returncode}): {status.stdout.strip()} {status.stderr.strip()}",
          file=sys.stderr, flush=True)
