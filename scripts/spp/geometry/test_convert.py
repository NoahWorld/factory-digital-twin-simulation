"""Run with the worker's Python environment: python -B geometry/test_convert.py."""

import json
from pathlib import Path
import struct
import tempfile
import unittest

import numpy as np

from convert import convert, read_frames
from mesh import write_glb
from ground import grid_style, grid_number
from structure import FrameIndex, MIB, Unavailable, is_group


class Node(list):
    def __init__(self, key, children=(), position=None, meshes=()):
        super().__init__(children)
        self.id = key
        self.mesh_ids = meshes
        self.translation = position
        self.matrix = None
        if position is not None:
            transform = np.eye(4)
            transform[:3, 3] = position
            self.matrix = transform.T.ravel()

    def material(self):
        return None


class Triangle:
    triangle_count = 1

    def arrays(self):
        return {"vertices": [[0, 0, 0], [1, 0, 0], [0, 1, 0]], "indices": [0, 1, 2]}


class ConversionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.points = [[1, 2, 3], [6, 9, 10], [8, 8, 8]]
        self.frame = {"id": "f1", "position": [4, 5, 6], "objects": [
            {"id": f"n{i}", "position": p} for i, p in enumerate(self.points, start=1)]}

    def root(self, key, points=None, origin=None):
        points = self.points if points is None else points
        branch = Node(key+1, [Node(key+2+i, position=p, meshes=[88]) for i, p in enumerate(points)])
        return Node(key, [branch], position=origin or self.frame["position"])

    def test_visible_instance_uses_target_and_placement_without_default_symbol(self):
        part = Node(70, position=[0, 2, 0], meshes=[2])
        def instance(key, x):
            node = Node(key, position=[x, 0, 0])
            node.class_name = "Instance"
            node.instance_target = lambda: part
            return node
        default = Node(9, meshes=[1])
        imported = Node(10, [instance(11, 1), instance(12, 4)])
        machine = Node(5, [Node(6, [default, imported])], position=[2, 3, 0])
        root = Node(1, [Node(2, [Node(3, meshes=[3])]), Node(4, [machine])])
        ids = {(2, 3, 0): "n1"}
        for name, mask, count in [("visible", "01", 2), ("unknown", "0", 3)]:
            target = self.folder / (name + ".glb")
            write_glb(root, ids, {i: Triangle() for i in range(1, 4)}, target, MIB,
                      masks={"root": "0", "n1": mask})
            data = target.read_bytes()
            nodes = json.loads(data[20:20+struct.unpack_from("<I", data, 12)[0]])["nodes"]
            self.assertEqual(len(nodes), count)
            self.assertEqual(nodes[-1]["mesh"], nodes[-2]["mesh"])
            self.assertEqual([n["matrix"][12:15] for n in nodes[-2:]], [[3, 0, -5], [6, 0, -5]])
            self.assertTrue(all(n["extras"]["deviceId"] == "n1" for n in nodes))

    def test_cycle_through_instance_is_rejected(self):
        node = Node(11)
        node.class_name = "Instance"
        node.instance_target = lambda: node
        with self.assertRaises(Unavailable):
            write_glb(node, {}, {}, self.folder / "cycle.glb", MIB)

    def test_only_flat_icons_can_request_plant_library_graphics(self):
        class Solid(Triangle):
            id = 2
            def arrays(self):
                return {"vertices": [[0, 0, 0], [1, 0, 0], [0, 0, 1]], "indices": [0, 1, 2]}
        target = self.folder / "supplement.glb"
        root = Node(20, [Node(21, [Node(22, position=[1, 2, 0], meshes=[2]),
                                    Node(23, position=[3, 4, 0], meshes=[3])])])
        calls = []
        def supplement(key):
            calls.append(key)
            return "Station", [(np.eye(4), Solid(), None)]
        write_glb(root, {(1, 2, 0): "n1", (3, 4, 0): "n2"},
                  {2: Triangle(), 3: Solid()}, target, MIB, standard=supplement)
        self.assertEqual(calls, ["n1"])
        data = target.read_bytes()
        scene = json.loads(data[20:20+struct.unpack_from("<I", data, 12)[0]])
        self.assertEqual(len(scene["meshes"]), 3)
        self.assertEqual([n["extras"]["deviceId"] for n in scene["nodes"]], ["n1", "n1", "n2"])

    def test_generic_group_record_requires_complete_layout(self):
        data = bytearray(43)
        data[20] = data[25] = data[34] = 1
        struct.pack_into("<I", data, 35, 1)
        self.assertTrue(is_group(data, 0, len(data)))
        self.assertFalse(is_group(data, 0, len(data) - 1))
        data[20] = 2
        self.assertFalse(is_group(data, 0, len(data)))

    def test_unique_match_and_axis_conversion(self):
        n = self.root(377, list(reversed(self.points)))
        other = self.root(555, origin=[-2, 3, 4])
        matched, links, hits, total = FrameIndex([other, n]).match(self.frame)
        self.assertIs(matched, n)
        self.assertEqual((hits, total), (3, 3))
        target = self.folder / "frame.glb"
        size, linked = write_glb(n, links, {88: Triangle()}, target, MIB)
        self.assertEqual(linked, 3)
        file = target.read_bytes()
        magic, version, length, metadata, chunk = struct.unpack_from("<4sIIII", file)
        self.assertEqual((magic, version, chunk), (b"glTF", 2, 0x4E4F534A))
        self.assertEqual((size, length), (len(file), len(file)))
        scene = json.loads(file[20:20+metadata])
        self.assertEqual(len(scene["meshes"]), 1)
        self.assertEqual(len(scene["nodes"]), 3)
        self.assertEqual(scene["nodes"][-1]["extras"]["deviceId"], "n1")
        self.assertEqual(scene["nodes"][-1]["matrix"][12:15], [1., 3., -2.])

    def test_unbound_floor_survives_alongside_linked_equipment(self):
        class Slab:
            triangle_count = 2

            def arrays(self):
                return {"vertices": [[-400, -300, 0], [400, -300, 0], [400, 300, 0], [-400, 300, 0]],
                        "indices": [0, 1, 2, 0, 2, 3]}

        root = self.root(9)
        _, links, _, _ = FrameIndex([root]).match(self.frame)
        root[0].append(Node(18, position=[0, 0, -1], meshes=[90]))
        target = self.folder / "assembly.glb"
        _, linked = write_glb(root, links, {88: Triangle(), 90: Slab()}, target, MIB)
        data = target.read_bytes()
        scene = json.loads(data[20:20 + struct.unpack_from("<I", data, 12)[0]])
        self.assertEqual(linked, 3)
        visible = [scene["nodes"][i] for i in scene["scenes"][0]["nodes"]]
        self.assertEqual(len(visible), 4)
        floor, = [node for node in visible if "deviceId" not in node["extras"]]
        self.assertEqual(floor["matrix"][12:15], [0., -1., 0.])
        primitive, = scene["meshes"][floor["mesh"]]["primitives"]
        positions = scene["accessors"][primitive["attributes"]["POSITION"]]
        self.assertEqual(positions["min"], [-400, -300, 0])
        self.assertEqual(positions["max"], [400, 300, 0])
        self.assertEqual(scene["accessors"][primitive["indices"]]["count"], 6)

    def test_ambiguous_frames_and_weak_matches_are_rejected(self):
        with self.assertRaises(Unavailable):
            FrameIndex([self.root(11), self.root(44)]).match(self.frame)
        with self.assertRaises(Unavailable):
            FrameIndex([self.root(77, self.points[:1])]).match(self.frame)

    def test_single_device_requires_matching_frame_origin(self):
        self.frame["objects"] = self.frame["objects"][:1]
        FrameIndex([self.root(10, self.points[:1])]).match(self.frame)
        with self.assertRaises(Unavailable):
            FrameIndex([self.root(20, self.points[:1], [9, 9, 9])]).match(self.frame)

    def test_collocated_objects_do_not_receive_incorrect_ids(self):
        self.points.append(self.points[0])
        self.frame["objects"].append({"id": "n4", "position": self.points[0]})
        _, links, _, _ = FrameIndex([self.root(10)]).match(self.frame)
        self.assertNotIn((1, 2, 3), links)

    def test_grid_style_is_optional_and_supports_both_number_encodings(self):
        def style(values):
            return grid_style(b'\nAttribute_GridConfig {\nName "GridConfiguration"\nValue ' + values + b'\n}\n')
        self.assertEqual(grid_number(b"D0000f03f"), 1)
        self.assertEqual(style(b"-2144132591 0 0 0 240 1 1 12 d000000000000e03f 2 0 2500"),
                         {"color": "#112233", "spacing": .5})
        self.assertEqual(style(b"1 12345 240 2 0 1 0.2 1 2 1 2 0 2500"), {"spacing": 1})
        for bad in (b"", b"-1 broken", b"1 12345 240 1 1 1 nan 2 0 2500", b"1 2 3 30"):
            self.assertEqual(style(bad), {})

    def test_frame_ground_does_not_add_meshes_or_override_explicit_false(self):
        ground = {"ShowBasePlate": False, "ShowGrid": True, "min": [-3, -6, 0], "max": [1, 2, 4]}
        target = self.folder / "with-view.glb"
        write_glb(self.root(7), {}, {88: Triangle()}, target, MIB, ground)
        data = target.read_bytes()
        scene = json.loads(data[20:20 + struct.unpack_from("<I", data, 12)[0]])
        self.assertEqual(scene["scenes"][0]["extras"]["plantGround"], ground)
        self.assertEqual(len(scene["nodes"]), 3)

    def test_limits_and_cycles(self):
        target = self.folder / "frame.glb"
        with self.assertRaises(Unavailable):
            write_glb(self.root(40), {}, {88: Triangle()}, target, 16)
        n = Node(42)
        n.append(n)
        with self.assertRaises(Unavailable):
            write_glb(n, {}, {}, target, MIB)
        self.assertFalse(target.exists())

    def test_malformed_input_only_returns_controlled_warnings(self):
        meta = self.folder / "frames.json"
        meta.write_text(json.dumps({"frames": [self.frame]}), "utf-8-sig")
        source = self.folder / "bad.spp"
        source.write_bytes(b"invalid")
        convert(source, meta, self.folder)
        first = json.loads((self.folder / "geometry.json").read_text("utf-8"))["frames"][0]
        self.assertFalse(first["hasModel"])
        self.assertNotIn(str(self.folder), first["warning"])
        self.frame["id"] = "../escape"
        meta.write_text(json.dumps({"frames": [self.frame]}), "utf-8")
        with self.assertRaises(Unavailable):
            read_frames(meta)


if __name__ == "__main__":
    unittest.main()
