"""Embedded Plant JT 10 texture attributes. No external paths or image decoders."""

from dataclasses import dataclass
import struct
import zlib

import numpy as np

TEXTURE = bytes.fromhex('7310dd10c82ad1119b6b0080c7bb5997')


@dataclass(frozen=True, eq=False)
class Raster:
    width: int
    height: int
    pixels: bytes

    def png(self):
        def chunk(kind, data):
            return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))
        # Plant's first scanline is at the bottom. glTF uses a top-left origin.
        stride = self.width * 4
        rows = b''.join(b'\0'+self.pixels[i:i+stride] for i in range(len(self.pixels)-stride, -1, -stride))
        header = struct.pack('>IIBBBBB', self.width, self.height, 8, 6, 0, 0, 0)
        return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header) +
                chunk(b'IDAT', zlib.compress(rows, 3)) + chunk(b'IEND', b''))


class Images:
    def __init__(self):
        self.refs = {}
        self.data = {}

    def collect(self, guid, body):
        if len(body) < 14:
            return
        key = struct.unpack_from('<I', body, 1)[0]
        if guid == TEXTURE and len(body) >= 279 and body[0] == 3 and body[5] == 2:
            # Only inlined RGB(A) level 0. Mipmaps are rebuilt by the viewer.
            width, height = struct.unpack_from('<HH', body, 257)
            size = struct.unpack_from('<I', body, 275)[0]
            if (0 < width <= 8192 and 0 < height <= 8192 and size in (width*height*3, width*height*4)
                    and 279+size <= len(body)):
                pixels = np.frombuffer(body, dtype=np.uint8, count=size, offset=279).reshape(height, width, -1)
                step = max(1, (max(width, height)+2047)//2048)
                pixels = pixels[::step, ::step]
                if pixels.shape[2] == 3:
                    pixels = np.concatenate([pixels, np.full((*pixels.shape[:2], 1), 255, np.uint8)], axis=2)
                self.data[key] = Raster(pixels.shape[1], pixels.shape[0], pixels.tobytes())
        elif body[0] == 2 and body[5] == 1:
            count = struct.unpack_from('<I', body, 10)[0]
            if 0 < count <= 32 and 14+count*4 <= len(body):
                self.refs[key] = struct.unpack_from(f'<{count}I', body, 14)

    def bindings(self):
        return {node: self.data[k] for node, refs in self.refs.items() for k in refs if k in self.data}


def planar_uv(vertices):
    # Stock label plates have a single rectangular face. Never project a
    # 2D icon onto an arbitrary curved part whose authored UVs are unavailable.
    points = np.asarray(vertices)
    if points.shape != (4, 3):
        return None
    size = np.ptp(points, axis=0)
    axes = np.flatnonzero(size > 1e-6)
    if len(axes) != 2:
        return None
    uv = (points[:, axes] - points[:, axes].min(axis=0)) / size[axes]
    if not np.allclose(uv, np.rint(uv)) or len(np.unique(uv, axis=0)) != 4:
        return None
    uv[:, 1] = 1 - uv[:, 1]
    return uv


def panorama_uv(vertices):
    """Only accept a Z-up hemisphere centered on the local origin."""
    if len(vertices) < 32:
        return None
    radii = np.linalg.norm(vertices, axis=1)
    radius = radii.max()
    if radius <= 0 or radii.min() < radius*.999:
        return None
    x, y, z = (vertices/radius).T
    if z.min() < -.001 or z.min() > .001 or z.max() < .999 or min(np.ptp(x), np.ptp(y)) < 1.98:
        return None
    return np.column_stack([np.arctan2(y, x)/(2*np.pi)+.5, np.arccos(np.clip(z, 0, 1))/np.pi])
