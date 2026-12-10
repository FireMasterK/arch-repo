#!/usr/bin/env python3
"""Seeds a throwaway homeserver with the data a training workload needs.

The profiling workload for lightning-matrix wants a client that is already
logged in, with rooms that have history, attachments and images to decode. This
script registers a few users on a local homeserver through the admin shared
secret, creates a space with several rooms, fills them with messages, uploads
media and sends image events. It only uses the client-server and admin HTTP
APIs, so it needs nothing beyond the Python standard library.

The result is printed as JSON so the caller (profile-train.sh) can point the
client at a room that is known to be busy.
"""

import argparse
import base64
import hashlib
import hmac
import json
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib

# A 1x1 transparent GIF and a small baseline JPEG: enough for the client to
# take the "not a PNG" path through its image loader and thumbnailer.
GIF_BYTES = base64.b64decode(
    "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")
JPEG_BYTES = base64.b64decode(
    "/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////"
    "////////////////////////////////////////////////////wgALCAABAAEB"
    "AREA/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA=")
# A 240x160 lossy WebP. Qt only decodes it through the qt6-imageformats plugin,
# so the timeline either exercises the plugin or the image-failure path.
WEBP_BYTES = base64.b64decode(
    "UklGRiYCAABXRUJQVlA4IBoCAABwEwCdASrwAKAAPqFQok4mJKMiIEh4wBQJZ27gBe+Q"
    "v/1EHYA/QD+Ac3/kf3NKo/4CRJcL+gXm5n+r7ACmpHVbtuO16+MlZ917AcPx+QZYd3/+"
    "3/////////8eaov6c/xP/6r6cTJC5//l5//////////hkLyDDH///XNH//voW247XsBw/"
    "HgB27f+bjtewHHad4ZHVbtuO16NP8Bt8ol23HazwAD+9khu5d472CAYJjWTc7ThOWAFO"
    "E5n5a3yuWJ2S67n41yUY2vGpFJHesxE+iqKoKLLHapSYzwfsx/NNa7ay6wK6IpExdRd"
    "HLiEmvPnQXjpMa2rYpCFT8dAiCBrfR1/a5w0hk07xzhqYIqN2fd49dxwhH68edY6j41U"
    "519vAbd35W4FZuDku3Q1VQit+2cY7MOwWnno8i+8IqhzhUMQ1GnqSitI2Su+P2M9bhNL"
    "129YAPUPQPrUGBTFRoq8DwbaFk00Pv9EfC1oHctTxZiL0YO8TEZ9E7Io+PudysOvCmte"
    "vJRazoBNG8dC4NXOE27ca4V9b8LYkhhb/8cJrvdGHoaMfkm1432biweDfPrNYY68lEMz"
    "RQYiKS/Z1t/PknkPVZkyoQeDm2lw3Yb5qhMkd7a+dvSHAv939qaoZ9+NSsjmoAa9wswz"
    "sK6CcK5PpOg2PrwCDnEbjwG/yNDnrGrkIUC1lIj6XCHKSvjEQ+poF9JrkQiCAAAA")


def request(method, url, body=None, token=None, headers=None, raw=None,
            attempts=8):
    data = None
    hdrs = dict(headers or {})
    if raw is not None:
        data = raw
    elif body is not None:
        data = json.dumps(body).encode()
        hdrs["Content-Type"] = "application/json"
    if token:
        hdrs["Authorization"] = "Bearer " + token
    delay = 1.0
    for attempt in range(attempts):
        req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
        try:
            with urllib.request.urlopen(req, timeout=60) as response:
                payload = response.read()
            break
        except urllib.error.HTTPError as error:
            detail = error.read().decode("utf-8", "replace")
            # A freshly started homeserver rate limits bursts of writes. The
            # retry hint is authoritative; anything else is a real failure.
            if error.code == 429 and attempt + 1 < attempts:
                try:
                    wait = json.loads(detail).get("retry_after_ms", 0) / 1000.0
                except ValueError:
                    wait = 0
                time.sleep(min(max(wait, delay), 30))
                delay *= 1.5
                continue
            raise SystemExit(
                "seed: %s %s failed: %s %s" % (method, url, error.code, detail))
    else:
        raise SystemExit("seed: %s %s kept failing with 429" % (method, url))
    if not payload:
        return {}
    try:
        return json.loads(payload)
    except ValueError:
        return {}


def png(width, height, rgb):
    """Builds an RGB PNG without any third-party imaging library."""
    raw = bytearray()
    row = bytes(rgb) * width
    for _ in range(height):
        raw += b"\x00" + row

    def chunk(tag, payload):
        out = struct.pack(">I", len(payload)) + tag + payload
        return out + struct.pack(">I", zlib.crc32(tag + payload) & 0xFFFFFFFF)

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(bytes(raw), 6))
            + chunk(b"IEND", b""))


class Homeserver:
    def __init__(self, base_url, server_name, shared_secret):
        self.base_url = base_url.rstrip("/")
        self.server_name = server_name
        self.shared_secret = shared_secret
        self.last_token = ""

    def url(self, path):
        return self.base_url + path

    def register(self, localpart, password):
        nonce = request("GET", self.url("/_synapse/admin/v1/register"))["nonce"]
        mac = hmac.new(self.shared_secret.encode(), digestmod=hashlib.sha1)
        mac.update(nonce.encode())
        mac.update(b"\x00")
        mac.update(localpart.encode())
        mac.update(b"\x00")
        mac.update(password.encode())
        mac.update(b"\x00")
        mac.update(b"notadmin")
        result = request(
            "POST", self.url("/_synapse/admin/v1/register"), {
                "nonce": nonce,
                "username": localpart,
                "password": password,
                "mac": mac.hexdigest(),
                "admin": False,
            })
        return result["user_id"]

    def login(self, localpart, password):
        result = request("POST", self.url("/_matrix/client/v3/login"), {
            "type": "m.login.password",
            "identifier": {"type": "m.id.user", "user": localpart},
            "password": password,
            "initial_device_display_name": "lightning profiling",
        })
        self.last_token = result["access_token"]
        return result["access_token"]

    def recent_bodies(self, token, room, limit=200):
        path = "/_matrix/client/v3/rooms/%s/messages?dir=b&limit=%d" % (
            urllib.parse.quote(room), limit)
        result = request("GET", self.url(path), None, token)
        bodies = []
        for event in result.get("chunk", []):
            body = event.get("content", {}).get("body")
            if isinstance(body, str):
                bodies.append(body)
        return bodies

    def recent_event_types(self, token, room, limit=50):
        path = "/_matrix/client/v3/rooms/%s/messages?dir=b&limit=%d" % (
            urllib.parse.quote(room), limit)
        result = request("GET", self.url(path), None, token)
        return [event.get("type") for event in result.get("chunk", [])]

    def create_room(self, token, **options):
        return request("POST", self.url("/_matrix/client/v3/createRoom"),
                       options, token)["room_id"]

    def send(self, token, room, content, event_type="m.room.message"):
        txn = hashlib.sha1(repr(content).encode()).hexdigest()[:24]
        path = "/_matrix/client/v3/rooms/%s/send/%s/%s" % (
            urllib.parse.quote(room), urllib.parse.quote(event_type), txn)
        return request("PUT", self.url(path), content, token)["event_id"]

    def state(self, token, room, event_type, content, key=""):
        path = "/_matrix/client/v3/rooms/%s/state/%s/%s" % (
            urllib.parse.quote(room), urllib.parse.quote(event_type),
            urllib.parse.quote(key))
        return request("PUT", self.url(path), content, token)

    def upload(self, token, data, filename, content_type):
        path = "/_matrix/media/v3/upload?filename=" + urllib.parse.quote(filename)
        return request("POST", self.url(path), token=token,
                       headers={"Content-Type": content_type},
                       raw=data)["content_uri"]

    def user_id(self, localpart):
        return "@%s:%s" % (localpart, self.server_name)


def seed(hs, args):
    password = args.password
    accounts = {}
    for localpart in args.users:
        hs.register(localpart, password)
        accounts[localpart] = hs.login(localpart, password)

    owner = args.users[0]
    owner_token = accounts[owner]
    owner_id = hs.user_id(owner)
    others = [hs.user_id(u) for u in args.users[1:]]

    # A display name and an avatar on every account exercises profile lookups
    # and the avatar download path at sync time.
    for index, localpart in enumerate(args.users):
        token = accounts[localpart]
        request("PUT", hs.url("/_matrix/client/v3/profile/%s/displayname"
                              % urllib.parse.quote(hs.user_id(localpart))),
                {"displayname": "%s (profiled)" % localpart.title()}, token)
        if index % 2 == 0:
            avatar = hs.upload(token, png(96, 96, (40 + index * 20, 90, 160)),
                               "avatar-%s.png" % localpart, "image/png")
            request("PUT", hs.url("/_matrix/client/v3/profile/%s/avatar_url"
                                  % urllib.parse.quote(hs.user_id(localpart))),
                    {"avatar_url": avatar}, token)

    # The images the timeline will load. Different sizes and formats keep the
    # thumbnailer, the decoder and the animation paths busy.
    media = {
        "coast": (hs.upload(owner_token, png(640, 400, (20, 110, 200)),
                            "coast.png", "image/png"),
                  "coast.png", "image/png", 640, 400),
        "portrait": (hs.upload(owner_token, png(320, 480, (200, 130, 60)),
                               "portrait.png", "image/png"),
                     "portrait.png", "image/png", 320, 480),
        "tiny": (hs.upload(owner_token, GIF_BYTES, "tiny.gif", "image/gif"),
                 "tiny.gif", "image/gif", 1, 1),
        "photo": (hs.upload(owner_token, JPEG_BYTES, "photo.jpg", "image/jpeg"),
                  "photo.jpg", "image/jpeg", 1, 1),
        "gradient": (hs.upload(owner_token, WEBP_BYTES, "gradient.webp",
                               "image/webp"),
                     "gradient.webp", "image/webp", 240, 160),
    }

    rooms = {}
    for name, topic in args.rooms:
        room = hs.create_room(
            owner_token,
            name=name,
            topic=topic,
            preset="private_chat",
            invite=others,
            initial_state=[{
                "type": "m.room.history_visibility",
                "state_key": "",
                "content": {"history_visibility": "shared"},
            }],
        )
        rooms[name] = room
        for other in args.users[1:]:
            request("POST", hs.url("/_matrix/client/v3/rooms/%s/join"
                                   % urllib.parse.quote(room)),
                    None, accounts[other])

    # A space that holds every room: the client builds its space tree from
    # m.space.child state and shows the rooms nested under it.
    space = hs.create_room(owner_token, name="Profiling Space",
                           preset="private_chat", invite=others,
                           creation_content={"type": "m.space"})
    for other in args.users[1:]:
        request("POST", hs.url("/_matrix/client/v3/rooms/%s/join"
                               % urllib.parse.quote(space)), None, accounts[other])
    for index, (name, room) in enumerate(rooms.items()):
        hs.state(owner_token, space, "m.space.child",
                 {"via": [hs.server_name], "order": str(index).zfill(2)},
                 key=room)

    # An end-to-end encrypted room with the training account as its only
    # member. Opening it makes the client establish Olm sessions, claim one-time
    # keys, share and rotate Megolm sessions and encrypt its own sends, none of
    # which an unencrypted room reaches. It carries no seeded history, so the
    # encryption state is the only thing the client has to interpret.
    secure = hs.create_room(
        owner_token,
        name="secure",
        topic="End-to-end encrypted room for the profiling workload",
        preset="private_chat",
        initial_state=[
            {"type": "m.room.history_visibility", "state_key": "",
             "content": {"history_visibility": "shared"}},
            {"type": "m.room.encryption", "state_key": "",
             "content": {"algorithm": "m.megolm.v1.aes-sha2"}},
        ],
    )
    rooms["secure"] = secure
    hs.state(owner_token, space, "m.space.child",
             {"via": [hs.server_name],
              "order": str(len(rooms) - 1).zfill(2)}, key=secure)

    # Room avatars and a topic per room: topics are rendered as rich text.
    palette = [(200, 60, 60), (60, 160, 90), (90, 90, 220), (210, 170, 40)]
    for index, (name, room) in enumerate(rooms.items()):
        avatar = hs.upload(owner_token, png(64, 64, palette[index % 4]),
                           "room-%d.png" % index, "image/png")
        hs.state(owner_token, room, "m.room.avatar", {"url": avatar})

    # Timeline content. Long text, code blocks, quotes, mentions, replies and
    # reactions all go through different rendering and indexing paths. The
    # encrypted room stays empty: its own traffic is what the workload sends.
    for name, room in rooms.items():
        if name == "secure":
            continue
        authors = [owner_token] + [accounts[u] for u in args.users[1:]]
        for index in range(args.messages):
            token = authors[index % len(authors)]
            if index % 7 == 0:
                body = ("message %d in %s: the quick brown fox jumps over the "
                        "lazy dog" % (index, name))
            elif index % 7 == 1:
                body = "```rust\nfn main() { println!(\"msg %d\"); }\n```" % index
            elif index % 7 == 2:
                body = "> quoted reply %d\n> second line of the quote" % index
            elif index % 7 == 3:
                body = ("a longer paragraph %d, with enough words that the "
                        "client has to wrap and measure it in the timeline "
                        "layout, then repeat the same words again so the "
                        "height calculation is not trivial" % index)
            elif index % 7 == 4:
                body = "**bold** _italic_ `code` and a link https://example.com/%d" % index
            elif index % 7 == 5:
                body = "%s: ping %d" % (others[index % len(others)], index)
            else:
                body = "line one %d\nline two %d\nline three %d" % (index, index, index)
            response = hs.send(token, room, {
                "msgtype": "m.text",
                "body": body,
                "format": "org.matrix.custom.html",
                "formatted_body": body.replace("\n", "<br>"),
            })
            if index % 5 == 0:
                hs.send(token, room, {"msgtype": "m.emote",
                                      "body": "reacts to %d" % index})
            if index % 6 == 0:
                hs.send(token, room, {
                    "msgtype": "m.notice",
                    "body": "notice %d (indexed)" % index,
                })

        # Media messages: the client downloads, decodes and thumbnails these
        # when the timeline is opened.
        for uri, name, mimetype, width, height in media.values():
            hs.send(owner_token, room, {
                "msgtype": "m.image",
                "body": name,
                "url": uri,
                "info": {"mimetype": mimetype, "w": width, "h": height,
                         "size": 4096},
            })
        hs.send(owner_token, room, {
            "msgtype": "m.file",
            "body": "profiling-notes.txt",
            "url": hs.upload(owner_token, b"profiling notes\n" * 20,
                             "profiling-notes.txt", "text/plain"),
            "info": {"mimetype": "text/plain", "size": 320},
        })

    return {
        "user": owner,
        "password": password,
        "user_id": owner_id,
        # The owner's token, not the last login's: the encrypted room has no
        # other member, so only this account can read its timeline back.
        "access_token": owner_token,
        "space": space,
        "rooms": rooms,
        "busiest_room": max(rooms, key=lambda name: name),
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base-url", required=True)
    parser.add_argument("--server-name", required=True)
    parser.add_argument("--shared-secret", required=True)
    parser.add_argument("--password", default="profiling-password")
    parser.add_argument("--users", nargs="+", default=["trainer", "alex", "taylor"])
    parser.add_argument("--messages", type=int, default=60)
    parser.add_argument("--rooms", nargs="*", default=[
        ("general", "General chat for the profiling workload"),
        ("engineering", "#engineering: code, links and long paragraphs"),
        ("media", "Images, avatars and attachments"),
        ("direct", "A one to one conversation"),
    ])
    args = parser.parse_args()
    # nargs="*" turns the tuples into strings; rebuild them.
    rooms = []
    for item in args.rooms:
        if isinstance(item, (list, tuple)):
            rooms.append(tuple(item))
        elif ":" in item:
            name, topic = item.split(":", 1)
            rooms.append((name, topic.strip()))
        else:
            rooms.append((item, "%s (seeded)" % item))
    args.rooms = rooms

    homeserver = Homeserver(args.base_url, args.server_name,
                            args.shared_secret)
    print(json.dumps(seed(homeserver, args)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
