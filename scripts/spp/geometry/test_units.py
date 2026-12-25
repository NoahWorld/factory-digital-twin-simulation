"""Offline COM/JT unit matching regressions. Run with python -B geometry/test_units.py."""

from copy import deepcopy
from pathlib import Path
import unittest
from unittest.mock import MagicMock, patch

from convert import export_frames

from structure import FrameIndex, Unavailable


class Node(list):
    def __init__(self, key, position=None, children=()):
        super().__init__(children)
        self.id = key
        self.translation = position


def scaled(points, factor):
    return [[v * factor for v in point] for point in points]


def root(key, points, origin=None):
    children = [Node(key + 2 + i, p) for i, p in enumerate(points)]
    return Node(key, origin, [Node(key + 1, children=children)])


def frame(points, origin=None):
    return {"position": origin, "objects": [
        {"id": f"n{i}", "position": p} for i, p in enumerate(points, start=1)]}


class UnitMatchTests(unittest.TestCase):
    def setUp(self):
        self.points = [[1.207, -3.51, .003], [1.209, -3.51, .003], [2.981, 1, 0], [0, 2, -1]]
        self.origin = [-4, 8, .09]

    def test_convert_before_rounding_in_both_directions(self):
        node = root(1, self.points[::-1])
        index = FrameIndex([node])
        for scale in (1, .001, 1000):
            with self.subTest(scale=scale):
                supplied = frame(scaled(self.points, 1 / scale))
                original = deepcopy(supplied)
                matched, bindings, hits, total, result = index.match_with_scale(supplied)
                self.assertIs(matched, node)
                self.assertEqual((hits, total, result), (4, 4, scale))
                self.assertEqual(bindings, {tuple(p): f"n{i}" for i, p in enumerate(self.points, start=1)})
                self.assertEqual(index.match(supplied), (matched, bindings, hits, total))
                self.assertEqual(supplied, original)

    def test_nested_frame_origin_uses_same_units_as_its_children(self):
        nodes = [root(1, self.points, self.origin), root(15, self.points, [0, 0, 0])]
        supplied = frame(scaled(self.points, .001), scaled([self.origin], .001)[0])
        self.assertIs(FrameIndex(nodes).match(supplied)[0], nodes[0])

    def test_competing_unit_solutions_are_ambiguous(self):
        nodes = [root(1, self.points), root(25, scaled(self.points, 1000))]
        for order in (nodes, nodes[::-1]):
            with self.assertRaises(Unavailable):
                FrameIndex(order).match(frame(self.points))

    def test_do_not_infer_units_from_only_one_or_two_locations(self):
        for count in (1, 2):
            points = self.points[:count]
            index = FrameIndex([root(1, points, self.origin)])
            self.assertEqual(index.match_with_scale(frame(points, self.origin))[-1], 1)
            with self.assertRaises(Unavailable):
                index.match(frame(scaled(points, .001), scaled([self.origin], .001)[0]))

    def test_no_per_device_scale_or_arbitrary_factor(self):
        index = FrameIndex([root(1, self.points)])
        with self.assertRaises(Unavailable):
            index.match(frame(self.points[:2] + scaled(self.points[2:], .001)))
        with self.assertRaises(Unavailable):
            index.match(frame(scaled(self.points, 2)))

    def test_symmetric_coverage_and_missing_placements(self):
        extra = [[7, 8, 5]]
        for source, target in ((self.points + extra, self.points[:3]),
                               (self.points[:3], self.points + extra)):
            with self.assertRaises(Unavailable):
                FrameIndex([root(1, target)]).match(frame(scaled(source, .001)))
        # Three matches out of four still meet the original 75% threshold.
        partial = frame(scaled(self.points, .001))
        partial["objects"].append({"id": "unplaced"})
        _, _, hits, total, scale = FrameIndex([root(1, self.points[:3])]).match_with_scale(partial)
        self.assertEqual((hits, total, scale), (3, 4, 1000))

    def test_scale_overflow_is_not_treated_as_a_missing_point(self):
        supplied = frame(scaled(self.points[:3], .001) + [[1e308, 0, 0]])
        with self.assertRaises(Unavailable):
            FrameIndex([root(1, self.points[:3])]).match(supplied)

    def test_repeated_positions_stay_unbound(self):
        points = self.points + [self.points[0]]
        _, links, hits, total = FrameIndex([root(1, points)]).match(frame(scaled(points, .001)))
        self.assertEqual((hits, total), (5, 5))
        self.assertEqual(set(links.values()), {"n2", "n3", "n4"})

    def test_export_scales_com_bounds_not_scene_settings_or_model_inputs(self):
        supplied = frame(scaled(self.points, .001))
        supplied.update(id="f1", ground={"ShowGrid": False, "min": [-.007, -.005, 0], "max": [.006, .008, .009]})
        old = deepcopy(supplied)
        style = {"color": "#aabbcc", "spacing": .1}
        model = MagicMock()
        model.lsg.nodes.return_value = [root(1, self.points)]
        rows = [{"id": "f1", "hasModel": False}]
        with patch("convert.ferrojt.JtFile", return_value=model), patch("convert.write_glb", return_value=(256, 3)) as write:
            export_frames(Path("input.jt"), [supplied], Path("."), rows, style)
        self.assertEqual(rows, [{"id": "f1", "hasModel": True, "positionScale": 1000}])
        self.assertEqual(write.call_args.args[-1], {**style, "ShowGrid": False,
                                                     "min": [-7, -5, 0], "max": [6, 8, 9]})
        self.assertEqual(old, supplied)

    def test_failed_mesh_export_does_not_publish_factor(self):
        supplied = frame(scaled(self.points, .001))
        supplied["id"] = "f1"
        model = MagicMock()
        model.lsg.nodes.return_value = [root(1, self.points)]
        rows = [{"id": "f1", "hasModel": False}]
        with patch("convert.ferrojt.JtFile", return_value=model), patch("convert.write_glb", side_effect=Unavailable("no mesh")):
            export_frames(Path("input.jt"), [supplied], Path("."), rows, {})
        self.assertFalse(rows[0]["hasModel"])
        self.assertNotIn("positionScale", rows[0])
        self.assertEqual(rows[0]["warning"], "no mesh")


if __name__ == "__main__":
    unittest.main()
