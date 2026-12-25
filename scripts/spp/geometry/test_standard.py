"""Offline standard-device regressions, independent of a Plant installation."""

from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import numpy as np

from standard import standard_shapes
from structure import MIB


class Node(list):
    def __init__(self, key, children=(), ids=(), matrix=None, material=None):
        super().__init__(children)
        self.id = key
        self.mesh_ids = ids
        self.matrix = None if matrix is None else matrix.T.flatten()
        self._material = material

    def material(self):
        return self._material


class StandardTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.template = self.folder / "Station.s3d"
        self.template.write_bytes(b"fixture")
        self.cache = {}
        self.prepare = self.enterContext(patch("standard.prepare_jt"))
        self.reader = self.enterContext(patch("standard.ferrojt.JtFile"))
        self.mesh = SimpleNamespace(id=7, triangle_count=3)
        self.reader.return_value.lsg.meshes.return_value = [self.mesh]

    def get(self, kind="Station"):
        return standard_shapes(self.folder, kind, self.cache)

    def test_relative_transforms_anchor_and_material_inheritance(self):
        # The template placement must not become the new device position.
        outer = np.eye(4)
        outer[:3, 3] = [30, -18, 2]
        spin = np.array([[0, -1, 0, 0], [1, 0, 0, 0], [0, 0, 1, 0], [0, 0, 0, 1]])
        offset = np.eye(4)
        offset[:3, 3] = [1, 0, .65]
        red = {"diffuse": [1, 0, 0, 1]}
        green = {"diffuse": [0, 1, 0, 1]}
        shared = Node(4, ids=[7], matrix=offset)
        a = Node(2, [shared], matrix=spin)
        b = Node(3, [shared], material=green)
        self.reader.return_value.root.return_value = Node(1, [a, b], matrix=outer, material=red)
        first, second = self.get()
        np.testing.assert_allclose(first[0], spin @ offset)
        np.testing.assert_allclose(second[0], offset)
        self.assertEqual(first[1:], (self.mesh, red))
        self.assertEqual(second[1:], (self.mesh, green))

    def test_legacy_aliases_share_the_cached_template(self):
        self.reader.return_value.root.return_value = Node(1, ids=[7])
        for old, current in (("SingleProc", "Station"), ("ParallelProc", "ParallelStation"),
                             ("Assembly", "AssemblyStation"), ("Dismantle", "DismantleStation"),
                             ("Line", "Conveyor")):
            source = self.folder / (current + ".s3d")
            source.write_bytes(b"fixture")
            self.assertEqual(len(self.get(old)), 1)
            self.assertIs(self.get(old), self.get(current))
            self.assertEqual(self.prepare.call_args.args[0], source)
        self.assertEqual(self.reader.call_count, 5)

    def test_reject_unrecognized_types_missing_oversize_and_empty_sources(self):
        for kind in ("", "../Station", "Station.s3d", "STATION", "CustomStation", "Station/G", [], None):
            self.assertEqual(self.get(kind), [])
        self.assertEqual(standard_shapes(None, "Station", self.cache), [])
        self.assertEqual(self.get("Source"), [])
        self.template.write_bytes(b"")
        self.assertEqual(self.get(), [])
        with self.template.open("wb") as f:
            f.truncate(4 * MIB + 1)
        self.assertEqual(standard_shapes(self.folder, "Station", {}), [])
        self.prepare.assert_not_called()

    def test_optional_corrupt_or_empty_templates_do_not_break_import(self):
        self.prepare.side_effect = ValueError("unreadable")
        self.assertEqual(self.get(), [])
        self.assertEqual(self.get(), [])
        self.prepare.assert_called_once()
        self.prepare.side_effect = None
        self.reader.return_value.root.return_value = Node(1)
        self.assertEqual(standard_shapes(self.folder, "Station", {}), [])

    def test_invalid_branches_and_limits_discard_the_entire_template(self):
        cycle = Node(1)
        cycle.append(cycle)
        deep = Node(100, ids=[7])
        for key in range(70):
            deep = Node(key, [deep])
        for bad in (cycle, deep, Node(2, ids=[999]), Node(3, matrix=np.full((4, 4), np.nan)),
                    Node(4, [Node(5)] * 8192), Node(6, ids=[7] * 1025)):
            self.reader.return_value.root.return_value = Node(1000, [Node(2000, ids=[7]), bad])
            self.assertEqual(standard_shapes(self.folder, "Station", {}), [])
        self.reader.return_value.root.return_value = Node(1, ids=[7])
        self.mesh.triangle_count = 500001
        self.assertEqual(self.get(), [])


if __name__ == "__main__":
    unittest.main()
