#!/usr/bin/env python3
"""Minimal Garmin FIT decoder, Python 3 standard library only.

Usage: python3 -I tools/fitdump.py FILE.FIT

Decodes the file header, definition messages (with developer data flag),
normal and compressed-timestamp record headers, little/big endian data and
base types. Prints every data message as "gmsg=N name" followed by
"fNUM=value" pairs. Developer fields are printed by name, taken from the
field_description (206) messages. Checks the header and file CRCs.
"""
import struct
import sys
from datetime import datetime, timedelta, timezone

FIT_EPOCH = datetime(1989, 12, 31, tzinfo=timezone.utc)

MESG_NAMES = {
    0: "file_id", 1: "capabilities", 2: "device_settings", 3: "user_profile",
    12: "sport", 18: "session", 19: "lap", 20: "record", 21: "event",
    23: "device_info", 26: "workout", 27: "workout_step", 34: "activity",
    49: "file_creator", 72: "training_file", 101: "length", 103: "monitoring_info",
    104: "battery", 206: "field_description", 207: "developer_data_id",
}

# Low 5 bits of the base type byte -> (name, struct format, invalid value, size)
BASE_TYPES = {
    0: ("enum", "B", 0xFF, 1),
    1: ("sint8", "b", 0x7F, 1),
    2: ("uint8", "B", 0xFF, 1),
    3: ("sint16", "h", 0x7FFF, 2),
    4: ("uint16", "H", 0xFFFF, 2),
    5: ("sint32", "i", 0x7FFFFFFF, 4),
    6: ("uint32", "I", 0xFFFFFFFF, 4),
    8: ("float32", "f", None, 4),
    9: ("float64", "d", None, 8),
    10: ("uint8z", "B", 0, 1),
    11: ("uint16z", "H", 0, 2),
    12: ("uint32z", "I", 0, 4),
    14: ("sint64", "q", 0x7FFFFFFFFFFFFFFF, 8),
    15: ("uint64", "Q", 0xFFFFFFFFFFFFFFFF, 8),
    16: ("uint64z", "Q", 0, 8),
}

# (global msg, field num) -> (divisor, unit) for the fields of interest
SCALES = {
    (18, 7): (1000, "s"), (18, 8): (1000, "s"), (18, 9): (100, "m"), (18, 44): (100, "m"),
    (19, 7): (1000, "s"), (19, 8): (1000, "s"), (19, 9): (100, "m"),
}

CRC_TABLE = [0x0000, 0xCC01, 0xD801, 0x1400, 0xF001, 0x3C00, 0x2800, 0xE401,
             0xA001, 0x6C00, 0x7800, 0xB401, 0x5000, 0x9C01, 0x8801, 0x4400]


def fit_crc(data, crc=0):
    for byte in data:
        tmp = CRC_TABLE[crc & 0xF]
        crc = (crc >> 4) & 0x0FFF
        crc = crc ^ tmp ^ CRC_TABLE[byte & 0xF]
        tmp = CRC_TABLE[crc & 0xF]
        crc = (crc >> 4) & 0x0FFF
        crc = crc ^ tmp ^ CRC_TABLE[(byte >> 4) & 0xF]
    return crc


def decode_value(raw, base_type, endian):
    t = base_type & 0x1F
    if t == 7:
        return raw.split(b"\x00", 1)[0].decode("utf-8", "replace")
    if t == 13 or t not in BASE_TYPES:
        return raw.hex()
    _, fmt, invalid, size = BASE_TYPES[t]
    vals = []
    for i in range(0, len(raw) - size + 1, size):
        v = struct.unpack(endian + fmt, raw[i:i + size])[0]
        vals.append(None if v == invalid else v)
    if not vals:
        return None
    return vals[0] if len(vals) == 1 else vals


def show(v):
    if v is None:
        return "invalid"
    if isinstance(v, list):
        return "[" + ",".join(show(x) for x in v) + "]"
    if isinstance(v, str):
        return repr(v)
    return str(v)


def annotate(gmsg, num, v):
    if isinstance(v, int) and (gmsg, num) in SCALES:
        div, unit = SCALES[(gmsg, num)]
        return f"{show(v)} ({v / div:g} {unit})"
    if isinstance(v, int) and (num == 253 or (num == 2 and gmsg in (18, 19, 101))):
        return f"{show(v)} ({_iso(v)})"
    return show(v)


def _iso(ts):
    return (FIT_EPOCH + timedelta(seconds=ts)).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse(data):
    if len(data) < 14 or data[8:12] != b".FIT":
        raise ValueError("not a FIT file (missing .FIT signature at offset 8)")
    hsize, protocol = data[0], data[1]
    profile, dsize = struct.unpack_from("<HI", data, 2)
    hcrc = struct.unpack_from("<H", data, 12)[0] if hsize >= 14 else None
    end = hsize + dsize

    print(f"HEADER size={hsize} protocol=0x{protocol:02x} profile={profile} "
          f"data_size={dsize} file_size={len(data)}")
    if end + 2 > len(data):
        print(f"WARNING: data_size says the file ends at {end + 2}, file has {len(data)} bytes")

    defs = {}
    dev_fields = {}  # (developer_data_index, field_def_num) -> info dict
    last_ts = None
    pos = hsize
    count = 0
    while pos < end:
        rh = data[pos]
        pos += 1
        if rh & 0x80:
            # Compressed-timestamp header: data message, timestamp in low 5 bits
            local = (rh >> 5) & 0x03
            offset = rh & 0x1F
            if last_ts is None or local not in defs:
                raise ValueError("compressed header before a timestamp or definition")
            ts = (last_ts & ~0x1F) | offset
            if offset < (last_ts & 0x1F):
                ts += 0x20
            last_ts = ts
            compressed = True
        elif rh & 0x40:
            has_dev = bool(rh & 0x20)
            local = rh & 0x0F
            endian = ">" if data[pos + 1] else "<"
            gmsg = struct.unpack_from(endian + "H", data, pos + 2)[0]
            nf = data[pos + 4]
            p = pos + 5
            fields = []
            for _ in range(nf):
                fields.append((data[p], data[p + 1], data[p + 2]))
                p += 3
            devs = []
            if has_dev:
                nd = data[p]
                p += 1
                for _ in range(nd):
                    devs.append((data[p], data[p + 1], data[p + 2]))
                    p += 3
            pos = p
            defs[local] = {"gmsg": gmsg, "endian": endian, "fields": fields, "devs": devs}
            name = MESG_NAMES.get(gmsg, "unknown")
            print(f"DEF local={local} gmsg={gmsg} {name} endian={'big' if endian == '>' else 'little'}")
            print("    fields: " + " ".join(f"f{n}(size={s},type=0x{b:02x})" for n, s, b in fields))
            if devs:
                print("    dev fields: " + " ".join(f"dev{d}.f{n}(size={s})" for n, s, d in devs))
            continue
        else:
            local = rh & 0x0F
            compressed = False
            if local not in defs:
                raise ValueError(f"data message for undefined local type {local}")

        d = defs[local]
        values = {}
        order = []
        p = pos
        for num, size, bt in d["fields"]:
            if p + size > end:
                raise ValueError("data message runs past the end of the data section")
            values[num] = decode_value(data[p:p + size], bt, d["endian"])
            order.append(num)
            p += size
        dev_values = []
        for num, size, didx in d["devs"]:
            raw = data[p:p + size]
            p += size
            info = dev_fields.get((didx, num))
            base = info["base"] if info else 0x0D
            dev_values.append((didx, num, info, decode_value(raw, base, d["endian"])))
        pos = p

        gmsg = d["gmsg"]
        if not compressed and 253 in values and isinstance(values[253], int):
            last_ts = values[253]
        if compressed:
            values[253] = ts
            order.insert(0, 253)
        count += 1
        name = MESG_NAMES.get(gmsg, "unknown")
        tag = " (compressed ts)" if compressed else ""
        print(f"\n[{count:3d}] gmsg={gmsg} {name} local={local}{tag}")
        line = []
        for num in order:
            line.append(f"f{num}={annotate(gmsg, num, values[num])}")
        if line:
            print("    " + "  ".join(line))
        for didx, num, info, value in dev_values:
            if info:
                unit = f" {info['units']}" if info["units"] else ""
                print(f"    dev[{didx}] {info['name']}={show(value)}{unit} "
                      f"(field_def_num={num}, native_field_num={info['native']})")
            else:
                print(f"    dev[{didx}] f{num}={show(value)} (no field_description)")

        if gmsg == 206:
            didx = values.get(0)
            fnum = values.get(1)
            if isinstance(didx, int) and isinstance(fnum, int):
                dev_fields[(didx, fnum)] = {
                    "name": values.get(3) or f"dev{didx}_f{fnum}",
                    "units": values.get(8) or "",
                    "native": values.get(15),
                    "base": values.get(2) if isinstance(values.get(2), int) else 0x0D,
                }

    crc_file = struct.unpack_from("<H", data, end)[0] if end + 2 <= len(data) else None
    print("\nCRC")
    if hcrc is not None:
        ok = fit_crc(data[:12]) == hcrc
        print(f"    header crc: {'ok' if ok else 'MISMATCH'} (0x{hcrc:04x})")
    if crc_file is not None:
        ok = fit_crc(data[:end]) == crc_file
        print(f"    file crc:   {'ok' if ok else 'MISMATCH'} (0x{crc_file:04x})")
    if end + 2 < len(data):
        print(f"WARNING: {len(data) - end - 2} trailing bytes after the file CRC")


def main(argv):
    if len(argv) != 2:
        print("usage: python3 -I tools/fitdump.py FILE.FIT", file=sys.stderr)
        return 2
    with open(argv[1], "rb") as f:
        data = f.read()
    parse(data)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
