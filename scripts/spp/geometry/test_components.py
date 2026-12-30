"""Offline regressions for scene completion. No Plant process or vendor assets needed."""

import json
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch
import zlib

import numpy as np

from components import Components, placement, panel, path_shapes
from extrusion import SceneIndex, centerline, extrude, record
from mesh import write_glb
from structure import MIB, Unavailable, xyz
from test_convert import Node, Triangle
from textures import Images, Raster, TEXTURE, panorama_uv, planar_uv


class ComponentTests(unittest.TestCase):
    def test_projection_requires_a_centered_hemisphere(self):
        theta = np.linspace(0., np.pi*2, 65)
        vertices = np.r_[np.stack([np.cos(theta), np.sin(theta), np.zeros_like(theta)], axis=1),
                         [[0., 0., 1.]]]
        self.assertIsNone(panorama_uv(vertices + 2))
        uv = panorama_uv(vertices)
        np.testing.assert_allclose(uv[:-1, 1], .5)
        self.assertEqual(uv[-1, 1], 0)

    def test_uncompressed_rgb_is_expanded_and_pixel_budget_is_bounded(self):
        body = bytearray(279 + 4096*3)
        struct.pack_into('<BIB', body, 0, 3, 7, 2)
        struct.pack_into('<HH', body, 257, 4096, 1)
        struct.pack_into('<I', body, 275, 4096*3)
        body[279:282] = bytes([1, 2, 3])
        images = Images()
        images.collect(TEXTURE, body)
        self.assertEqual(images.data[7].width, 2048)
        self.assertEqual(images.data[7].pixels[:4], bytes([1, 2, 3, 255]))

    def test_left_and_right_arcs_and_elevation_use_plant_coordinates(self):
        route = [(0, 0, 1, .5), (0, np.pi/2, -2, 0), (0, -np.pi/2, -2, 0)]
        path = centerline(route)
        np.testing.assert_allclose(path[-1], [5, -4, .5, 0], atol=1.e-8)
        np.testing.assert_allclose(path[1], [1, 0, .5, 0])
        for invalid in [[(0, 0, -2, 0)], [(0, 99, -1, 0)], [(0, 0, 0, 0)]]:
            with self.assertRaises(Unavailable):
                centerline(invalid)

    def test_inherited_profile_and_instance_segments(self):
        template = record(b'"ExtrusionObject"\nUUIDNwObj a\nName "Name"\nValue "Route"\n'
                          b'Name "ExtConfiguration"\nValue 1\n "Lanes" {{ -0.5 0 } { 0.5 0 }  }  255 0 0 0 2\n')
        instance = record(b'"ExtrusionObject"\nNodeIndices 4 0\nOrigin a\nName "Position"\nValue 3\n 8 2 0\n'
                          b'PolycurveData 1 {\nPolycurveSegment 0 0 D00000040 0\n}')
        self.assertEqual(instance['Origin'], template['UUIDNwObj'])
        self.assertEqual(instance['indices'], (4, 0))
        v, f, c = next(extrude({**template, **instance}, 3, .8))
        np.testing.assert_allclose(v[[0, 3]], [[0, -1.5, .8], [2, 1.5, .8]])
        self.assertEqual((f.shape, c), ((2, 3), 255))
        with self.assertRaises(Unavailable):
            record(b'\nPolycurveData 1 {\nPolycurveSegment 0 inf 1 0\n}')

    def test_tube_diameter_and_com_units(self):
        data = {'segments': [(0, 0, 2, 0)], 'profiles': [(b'Tube', [(-.5, 0), (0, .5), (.5, 0)], 0, 3)]}
        shapes = path_shapes({'type': 'Pipe'}, data, {'Width': .0003, 'BaseHeight': .0005}, 1000, None, {})
        vertices = shapes[0].arrays()['vertices']
        np.testing.assert_allclose(vertices.max(axis=0), [2, .15, .65])
        self.assertFalse(path_shapes({'type': 'Pipe'}, {**data, 'AutoGraphicsActive': 0}, {}, 1, None, {}))

    def test_scaled_text_bounds_rotate_once(self):
        data = dict(rotation=[90, 1, 0, 0], min=[0, -.002, 0], max=[.004, 0, .00001],
                    text='名称 <text>', Color=65535, BackgroundColor=128, scale=[2, 2, 2])
        shape = panel({}, data, 1000)
        matrix = placement([1, 2, 3], data, scaled=False)
        np.testing.assert_allclose(matrix @ [*shape.arrays()['vertices'][1], 1], [5, 1.99, 1, 1])
        self.assertEqual(shape.extras['plantLabel']['text'], data['text'])
        self.assertEqual(shape.extras['plantLabel']['aspect'], 2)

    def test_duplicate_coordinates_require_validated_node_indices(self):
        coords = [(i, 0, 0) for i in (1, 2, 3, 4, 4)]
        root = Node(1, [Node(2, [Node(i+20, position=p) for i, p in enumerate(coords)])])
        data = [dict(name=str(i), indices=(0, i), Origin=b'parent', position=p) for i, p in enumerate(coords)]
        with patch('extrusion.read_objects', return_value=data):
            index = SceneIndex(None)
        frame = {'objects': [dict(name=str(i), id=f'n{i}', position=p) for i, p in enumerate(coords)]}
        known = {point: f'n{i}' for i, point in enumerate(coords[:3])}
        self.assertEqual(index.bindings(root, frame, 1, known)[24], 'n4')
        data[4]['indices'] = (0, 3)
        self.assertEqual(index.bindings(root, frame, 1, known), {})
        index.by_name['0'].append(data[0])
        self.assertIsNone(index.lookup('0', coords[0]))
        self.assertEqual(xyz([65.3165, 0, 0]), xyz([np.float32(65.3165), 0, 0]))

    def test_hidden_and_custom_graphics_are_not_replaced(self):
        coords = [(x, 1, 0) for x in range(4)]
        objects = [dict(id=f'n{i}', name='Test', type=kind, position=p)
                   for i, (kind, p) in enumerate(zip(['Comment','Comment','Comment','Unknown'], coords))]
        frame = dict(objects=objects, graphicMasks={'n2': '0'}, visuals={'n1': {'text': 'Caption'}})
        components = Components(frame, 1, None, None, {})
        root = Node(1, [Node(2, [Node(i+20, position=p, meshes=[1] if not i else []) for i,p in enumerate(coords)])])
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp)/'test.glb'
            write_glb(root, {p: f'n{i}' for i,p in enumerate(coords)}, {1:Triangle()}, target, MIB,
                      components=components)
            data = target.read_bytes()
        gltf = json.loads(data[20:20+struct.unpack_from('<I', data, 12)[0]])
        self.assertEqual(len(gltf['nodes']), 2)
        self.assertNotIn('plantLabel', gltf['nodes'][0]['extras'])
        self.assertIn('TEXCOORD_0', gltf['meshes'][1]['primitives'][0]['attributes'])
        self.assertEqual(gltf['scenes'][0]['extras']['plantCoverage']['counts'],
                         dict(native=1, generated=1, hidden=1, unresolved=1))

    def test_png_and_texture_binding_do_not_reference_files(self):
        images = Images()
        raster = Raster(1, 2, b'\0\0\xff\xff\xff\0\0\xff')
        payload = bytearray(287)
        struct.pack_into('<BIB', payload, 0, 3, 8, 2)
        struct.pack_into('<HH', payload, 257, 1, 2)
        struct.pack_into('<I', payload, 275, 8)
        payload[279:] = raster.pixels
        node = bytearray(18)
        struct.pack_into('<BIB', node, 0, 2, 4, 1)
        struct.pack_into('<II', node, 10, 1, 8)
        images.collect(b'', node)
        images.collect(TEXTURE, payload[:-1])
        self.assertFalse(images.bindings())
        images.collect(TEXTURE, payload)
        png = images.bindings()[4].png()
        length = struct.unpack_from('>I', png, 33)[0]
        self.assertEqual(zlib.decompress(png[41:41+length]), b'\0\xff\0\0\xff\0\0\0\xff\xff')
        self.assertIsNone(planar_uv([[0,0,0],[1,0,1],[0,1,0],[1,1,0]]))
        uv = planar_uv([[0,0,0],[1,0,0],[0,1,0],[1,1,0]])
        np.testing.assert_equal(uv, [[0,1],[1,1],[0,0],[1,0]])


if __name__ == '__main__':
    unittest.main()
