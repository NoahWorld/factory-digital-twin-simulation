"""Read only the optional scene grid style. Frame visibility comes from Plant COM."""

import math
import re
import struct
import zlib

import olefile


def grid_number(token):
    # The newer config stores doubles in little-endian hex. Uppercase D
    # encodes a double whose lower four bytes are zero.
    if re.fullmatch(rb"D[0-9a-fA-F]{8}", token):
        return struct.unpack("<d", bytes(4) + bytes.fromhex(token[1:].decode("ascii")))[0]
    if re.fullmatch(rb"d[0-9a-fA-F]{16}", token):
        return struct.unpack("<d", bytes.fromhex(token[1:].decode("ascii")))[0]
    return float(token)


def grid_style(header):
    # Stop before the first object. Object names and captions are not settings.
    header = header.partition(b"\nObject {")[0]
    match = re.search(rb'\nAttribute_GridConfig \{\s+Name "GridConfiguration"\s+Value ([^}\r\n]{1,2048})\s*}', header)
    if not match:
        return {}
    fields = match[1].split()
    result = {}
    try:
        # The legacy layout has no packed material. Do not treat its
        # first flag or the axis colour as a base plate colour.
        if len(fields) >= 6 and int(fields[0]) < 0:
            packed = int(fields[0]).to_bytes(4, "little", signed=True)
            result["color"] = "#" + packed[:3].hex()
            fields = fields[4:]
        elif len(fields) >= 4 and fields[0] in (b"0", b"1"):
            fields = fields[2:]
        else:
            return {}
        count = int(fields[1])
        if count < 1 or count > 32 or len(fields) != 5 + 3 * count:
            return {}
        steps = []
        for start in range(2, len(fields) - 3, 3):
            if fields[start] == b"1":
                value = grid_number(fields[start+2])
                if math.isfinite(value) and .00001 <= value <= 100000:
                    steps.append(value)
        if steps:
            result["spacing"] = min(steps)
        return result
    except (ValueError, OverflowError, IndexError):
        return {}


def read_grid(source, options=None):
    # The optional stream may have a shortened gzip trailer. Only inflate its
    # bounded header, even for a very large or malformed model.
    try:
        with olefile.OleFileIO(str(source)) as package:
            key = "SIMPLE++_3D"
            if not package.exists(key) or not 0 < package.get_size(key) <= 4 * 1024 * 1024:
                return {}
            with package.openstream(key) as stream:
                header = zlib.decompressobj(31).decompress(stream.read(65536), 65536)
        # Earlier JT layouts placed meshes here directly. A matching count
        # alone is insufficient evidence of a graphic group container.
        if options is not None and re.search(rb"(?m)^Version: 1\.7\.52\.\d+\b", header):
            options["group_containers"] = True
        return grid_style(header)
    except (OSError, ValueError, zlib.error, struct.error):
        return {}
