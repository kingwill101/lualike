"""Regenerate the portable root-locale case tables with ICU 78.3 (Unicode 17)."""
import ctypes as c
from ctypes.util import find_library
from pathlib import Path
import struct
import subprocess

version = subprocess.check_output(["pkg-config", "--modversion", "icu-uc"], text=True).strip()
if version != "78.3":
    raise RuntimeError(f"expected ICU 78.3, found {version}")
icu = c.CDLL(find_library("icuuc"))
directory = Path(__file__).resolve().parents[1] / "src/shared/unicode"
has_property = icu.u_hasBinaryProperty_78
has_property.argtypes = [c.c_int32, c.c_int]
has_property.restype = c.c_int8
for direction in ["Upper", "Lower"]:
    convert = getattr(icu, "u_strTo" + direction + "_78")
    convert.argtypes = [c.POINTER(c.c_uint16), c.c_int32, c.POINTER(c.c_uint16), c.c_int32, c.c_char_p, c.POINTER(c.c_int32)]
    records = bytearray()
    for cp in range(0x110000):
        text = chr(cp).encode("utf-16-le", "surrogatepass")
        length = len(text) // 2
        src = (c.c_uint16 * length)(*struct.unpack("<" + "H" * length, text))
        dst = (c.c_uint16 * 8)()
        status = c.c_int32()
        n = convert(dst, 8, src, length, b"", c.byref(status))
        assert status.value == 0 and 0 < n <= 3
        result = struct.pack("<" + "H" * n, *dst[:n])
        if result != text:
            records += struct.pack("<IB", cp, n) + result.ljust(6, b"\0")
    (directory / (direction.lower() + ".bin")).write_bytes(records)

# Context for default Final_Sigma. Ignore overlapping cased/ignorable
# characters when searching for the nearest significant character.
ranges = bytearray()
last = 0
for cp in range(0x110001):
    flag = 0 if cp == 0x110000 else 2 if has_property(cp, 50) else int(has_property(cp, 49))
    if flag != last:
        ranges += struct.pack("<IB", cp, flag)
        last = flag
(directory / "context.bin").write_bytes(ranges)
