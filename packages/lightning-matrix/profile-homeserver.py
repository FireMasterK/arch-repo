#!/usr/bin/env python3
"""Starts a throwaway Matrix homeserver for the training workload.

A profile is only worth collecting if the client actually runs its MatriX code
paths: login, initial sync, the room list, timelines with media, and sending.
That needs a homeserver, so this script brings up an ephemeral Synapse in a
private directory, seeds it with rooms and messages (profile-seed.py) and
prints the connection details as shell assignments:

    PROFILE_MATRIX_HOMESERVER='http://127.0.0.1:18008'
    PROFILE_MATRIX_USER_ID='@trainer:localhost'
    ...

`profile-train.sh` evals that output. `--stop` shuts the server down again.
Rate limits are raised in the generated config: the seeding script writes a few
hundred events in a burst, which a default-configured homeserver answers with
429s and multi-second back-offs.
"""

import argparse
import importlib.util
import json
import os
import secrets
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))

CONFIG_TEMPLATE = """\
server_name: "{server_name}"
pid_file: {pid_file}
listeners:
  - port: {port}
    type: http
    bind_addresses: ['127.0.0.1']
    tls: false
    x_forwarded: false
    resources:
      - names: [client, federation]
        compress: false
database:
  name: sqlite3
  args:
    database: {database}
log_config: {log_config}
media_store_path: {media_store}
uploads_path: {uploads}
registration_shared_secret: "{registration_secret}"
enable_registration: true
enable_registration_without_verification: true
report_stats: false
signing_key_path: {signing_key}
trusted_key_servers: []
suppress_key_server_warning: true
macaroon_secret_key: "{macaroon_secret}"
form_secret: "{form_secret}"
# The seeder writes hundreds of events back to back. Default limits answer
# that with 429s, which only makes the training run slower, never more
# realistic: the client only ever sees the seeded result.
rc_message:
  per_second: 10000
  burst_count: 10000
rc_registration:
  per_second: 10000
  burst_count: 10000
rc_login:
  address:
    per_second: 10000
    burst_count: 10000
  account:
    per_second: 10000
    burst_count: 10000
  failed_attempts:
    per_second: 10000
    burst_count: 10000
rc_joins:
  local:
    per_second: 10000
    burst_count: 10000
  remote:
    per_second: 10000
    burst_count: 10000
rc_invites:
  per_room:
    per_second: 10000
    burst_count: 10000
  per_user:
    per_second: 10000
    burst_count: 10000
rc_media_create:
  per_second: 10000
  burst_count: 10000
rc_key_requests:
  per_second: 10000
  burst_count: 10000
rc_federation:
  window_size: 1000
  sleep_limit: 10
  sleep_delay: 500
  reject_limit: 100000
  concurrent: 100
rc_presence:
  per_second: 10000
  burst_count: 10000
"""

LOG_CONFIG = """\
version: 1
formatters:
  precise:
    format: '%(asctime)s - %(name)s - %(lineno)d - %(levelname)s - %(message)s'
handlers:
  file:
    class: logging.FileHandler
    formatter: precise
    filename: {log_file}
root:
  level: WARNING
  handlers: [file]
disable_existing_loggers: false
"""


def free_port(start):
    for port in range(start, start + 200):
        with socket.socket() as probe:
            try:
                probe.bind(("127.0.0.1", port))
            except OSError:
                continue
            return port
    raise SystemExit("profile-homeserver: no free port near %d" % start)


def wait_for_server(base_url, deadline):
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(base_url + "/_matrix/client/versions",
                                        timeout=2):
                return True
        except (urllib.error.URLError, OSError):
            time.sleep(0.2)
    return False


def load_seeder():
    path = os.path.join(HERE, "profile-seed.py")
    spec = importlib.util.spec_from_file_location("profile_seed", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def stop(directory):
    pid_file = os.path.join(directory, "synapse.pid")
    try:
        with open(pid_file) as handle:
            pid = int(handle.read().strip())
    except (OSError, ValueError):
        return 0
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.kill(pid, sig)
        except ProcessLookupError:
            return 0
        for _ in range(50):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return 0
            time.sleep(0.1)
    return 0


def token_valid(base_url, token):
    request_headers = {"Authorization": "Bearer " + token}
    req = urllib.request.Request(base_url + "/_matrix/client/v3/account/whoami",
                                 headers=request_headers)
    try:
        with urllib.request.urlopen(req, timeout=5) as response:
            return response.status == 200
    except (urllib.error.HTTPError, OSError):
        return False


def start(args):
    directory = os.path.abspath(args.dir)
    seed_path = os.path.join(directory, "seed.json")

    # The PGO and BOLT stages run the same workload against the same profile
    # directory, so the second run finds a server and a seed from the first.
    # Reuse them when the stored credentials still work; otherwise start from a
    # clean directory, because a half-seeded database cannot be re-seeded.
    if os.path.exists(seed_path):
        try:
            with open(seed_path) as handle:
                existing = json.load(handle)
        except (OSError, ValueError):
            existing = {}
        if existing and wait_for_server(existing.get("base_url", ""),
                                        time.monotonic() + 1):
            if token_valid(existing["base_url"], existing.get("access_token", "")):
                return emit(existing)
        stop(directory)
        shutil.rmtree(directory, ignore_errors=True)

    os.makedirs(directory, exist_ok=True)
    log_file = os.path.join(directory, "homeserver.log")

    stop(directory)
    port = args.port or free_port(18008)
    values = {
        "server_name": args.server_name,
        "pid_file": os.path.join(directory, "synapse.pid"),
        "port": port,
        "database": os.path.join(directory, "homeserver.db"),
        "log_config": os.path.join(directory, "log.config"),
        "log_file": log_file,
        "media_store": os.path.join(directory, "media"),
        "uploads": os.path.join(directory, "uploads"),
        "registration_secret": secrets.token_urlsafe(32),
        "macaroon_secret": secrets.token_urlsafe(32),
        "form_secret": secrets.token_urlsafe(32),
        "signing_key": os.path.join(directory, "signing.key"),
    }
    os.makedirs(values["media_store"], exist_ok=True)
    os.makedirs(values["uploads"], exist_ok=True)
    with open(os.path.join(directory, "log.config"), "w") as handle:
        handle.write(LOG_CONFIG.format(log_file=log_file))
    config_path = os.path.join(directory, "homeserver.yaml")
    with open(config_path, "w") as handle:
        handle.write(CONFIG_TEMPLATE.format(**values))

    binary = shutil.which("synapse_homeserver")
    if binary is None:
        raise SystemExit("profile-homeserver: synapse_homeserver is not installed")
    with open(log_file, "a") as handle:
        process = subprocess.Popen(
            [binary, "--config-path", config_path],
            stdout=handle, stderr=subprocess.STDOUT,
            start_new_session=True)
    with open(values["pid_file"], "w") as handle:
        handle.write(str(process.pid))

    base_url = "http://127.0.0.1:%d" % port
    if not wait_for_server(base_url, time.monotonic() + args.timeout):
        stop(directory)
        raise SystemExit("profile-homeserver: the homeserver did not start "
                         "(see %s)" % log_file)

    seeder = load_seeder()
    homeserver = seeder.Homeserver(base_url, args.server_name,
                                   values["registration_secret"])
    seed_args = argparse.Namespace(
        users=[args.user, "alex", "taylor"],
        password=args.password,
        messages=args.messages,
        rooms=[
            ("general", "General chat for the profiling workload"),
            ("engineering", "#engineering: code, links and long paragraphs"),
            ("media", "Images, avatars and attachments"),
            ("direct", "A one to one conversation"),
        ],
    )
    result = seeder.seed(homeserver, seed_args)
    result["base_url"] = base_url
    result["directory"] = directory
    # The training script checks that the GUI really sent its message; the
    # token stays in this private file and is never printed. The seeder supplies
    # the owner's token, which is also the only member of the encrypted room.
    result.setdefault("access_token", homeserver.last_token)
    with open(os.path.join(directory, "seed.json"), "w") as handle:
        json.dump(result, handle)
    return emit(result)


def emit(seed):
    assignments = {
        "PROFILE_MATRIX_HOMESERVER": seed["base_url"],
        "PROFILE_MATRIX_USER_ID": seed["user_id"],
        "PROFILE_MATRIX_USER": seed["user"],
        "PROFILE_MATRIX_PASSWORD": seed["password"],
        "PROFILE_MATRIX_ROOM_ID": seed["rooms"]["general"],
        "PROFILE_MATRIX_MEDIA_ROOM_ID": seed["rooms"]["media"],
        "PROFILE_MATRIX_SECURE_ROOM_ID": seed["rooms"].get("secure", ""),
        "PROFILE_MATRIX_SPACE_ID": seed["space"],
        "PROFILE_MATRIX_DIR": seed["directory"],
    }
    for key, value in assignments.items():
        print("%s=%s" % (key, shlex.quote(str(value))))
    return 0


def check_text(directory, marker):
    """Reports whether the client's own message reached the homeserver."""
    path = os.path.join(directory, "seed.json")
    try:
        with open(path) as handle:
            seed = json.load(handle)
    except (OSError, ValueError):
        return 1
    token = seed.get("access_token")
    if not token:
        return 1
    seeder = load_seeder()
    homeserver = seeder.Homeserver(seed["base_url"], "localhost", "")
    for room in seed["rooms"].values():
        try:
            bodies = homeserver.recent_bodies(token, room)
        except SystemExit:
            continue
        if any(marker in body for body in bodies):
            print("sent=yes")
            return 0
    print("sent=no")
    return 1


def check_encrypted(directory, room):
    """Reports whether the encrypted room holds a ciphertext the client sent.

    The server cannot read the body, so the event type is the only evidence
    that the send path encrypted and delivered the message.
    """
    path = os.path.join(directory, "seed.json")
    try:
        with open(path) as handle:
            seed = json.load(handle)
    except (OSError, ValueError):
        return 1
    token = seed.get("access_token")
    if not token:
        return 1
    room = seed["rooms"].get(room, room)
    seeder = load_seeder()
    homeserver = seeder.Homeserver(seed["base_url"], "localhost", "")
    try:
        types = homeserver.recent_event_types(token, room)
    except SystemExit:
        return 1
    if "m.room.encrypted" in types:
        print("encrypted=yes")
        return 0
    print("encrypted=no")
    return 1


def device_count(directory):
    """Prints how many devices the training account has."""
    path = os.path.join(directory, "seed.json")
    try:
        with open(path) as handle:
            seed = json.load(handle)
    except (OSError, ValueError):
        return 1
    token = seed.get("access_token")
    if not token:
        return 1
    seeder = load_seeder()
    homeserver = seeder.Homeserver(seed["base_url"], "localhost", "")
    try:
        devices = seeder.request("GET",
                                 homeserver.url("/_matrix/client/v3/devices"),
                                 None, token).get("devices", [])
    except SystemExit:
        return 1
    print(len(devices))
    return 0


def check_login(directory, baseline):
    """Reports whether a client has signed in since the baseline count.

    The seeder itself holds devices, so a bare count says nothing; only a
    device that appeared after the client was started proves a login.
    """
    path = os.path.join(directory, "seed.json")
    try:
        with open(path) as handle:
            seed = json.load(handle)
    except (OSError, ValueError):
        return 1
    token = seed.get("access_token")
    if not token:
        return 1
    seeder = load_seeder()
    homeserver = seeder.Homeserver(seed["base_url"], "localhost", "")
    try:
        devices = seeder.request("GET",
                                 homeserver.url("/_matrix/client/v3/devices"),
                                 None, token).get("devices", [])
    except SystemExit:
        return 1
    if len(devices) > baseline:
        print("devices=%d baseline=%d" % (len(devices), baseline))
        return 0
    return 1


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--dir", required=True)
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--server-name", default="localhost")
    parser.add_argument("--user", default="trainer")
    parser.add_argument("--password", default="profiling-password")
    parser.add_argument("--messages", type=int, default=40)
    parser.add_argument("--timeout", type=float, default=120)
    parser.add_argument("--stop", action="store_true")
    parser.add_argument("--check-text", default="")
    parser.add_argument("--check-encrypted", default="")
    parser.add_argument("--check-login", nargs="?", type=int, const=0, default=None)
    parser.add_argument("--device-count", action="store_true")
    args = parser.parse_args()
    if args.stop:
        return stop(os.path.abspath(args.dir))
    if args.check_text:
        return check_text(os.path.abspath(args.dir), args.check_text)
    if args.check_encrypted:
        return check_encrypted(os.path.abspath(args.dir), args.check_encrypted)
    if args.device_count:
        return device_count(os.path.abspath(args.dir))
    if args.check_login is not None:
        return check_login(os.path.abspath(args.dir), args.check_login)
    return start(args)


if __name__ == "__main__":
    sys.exit(main())
