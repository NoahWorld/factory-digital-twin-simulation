"""Read optional Plant standard device meshes from the local BasicObjects library."""

from pathlib import Path
import tempfile

import ferrojt
import numpy as np

from structure import MIB, check, prepare_jt


# Match internal Plant classes only. No file paths, display names or custom
# library names supplied by the model are used to discover files.
_CLASSES = frozenset({
    "Source", "Drain", "Station", "ParallelStation", "AssemblyStation", "DismantleStation",
    "Buffer", "PlaceBuffer", "Store", "PickAndPlace", "Sorter", "FlowControl", "Frame",
    "Conveyor", "Track", "TwoLaneTrack", "AngularConverter", "Converter", "Turntable",
    "Turnplate", "FootPath", "Transporter", "Worker", "WorkerPool", "AGVPool", "Workplace",
    "Part", "Container",
})
_ALIASES = {
    "SingleProc": "Station", "ParallelProc": "ParallelStation",
    "Assembly": "AssemblyStation", "Dismantle": "DismantleStation", "Line": "Conveyor",
}


def _shapes(model):
    meshes = {}
    for mesh in model.lsg.meshes():
        check(len(meshes) < 512 and mesh.id not in meshes)
        meshes[mesh.id] = mesh
    shapes, ancestry = [], set()
    visited = triangles = 0

    def visit(node, matrix, inherited, depth):
        nonlocal visited, triangles
        visited += 1
        check(depth <= 64 and visited <= 8192 and node.id not in ancestry)
        ancestry.add(node.id)
        if node.matrix is not None:
            local = np.asarray(node.matrix, dtype=float).reshape(4, 4).T
            check(np.isfinite(local).all())
            # Drop placement of the template itself, retaining all child offsets
            # and native anchors (e.g. the opening of a Source or a Drain).
            if depth == 0:
                local = local.copy()
                local[:3, 3] = 0
            matrix = matrix @ local
            check(np.isfinite(matrix).all())
        surface = node.material() or inherited
        for mid in node.mesh_ids:
            mesh = meshes[mid]
            if not mesh.triangle_count:
                continue
            triangles += mesh.triangle_count
            check(mesh.triangle_count > 0 and triangles <= 500000 and len(shapes) < 1024)
            shapes.append((matrix, mesh, surface))
        if getattr(node, "class_name", None) == "Instance":
            target = node.instance_target()
            check(target is not None)
            visit(target, matrix, surface, depth + 1)
        for child in node:
            if child is not None:
                visit(child, matrix, surface, depth + 1)
        ancestry.remove(node.id)

    root = model.root()
    if root is not None:
        visit(root, np.eye(4), None, 0)
    return shapes


def standard_shapes(directory, kind, cache):
    """Get (local Z-up matrix, JT mesh, material) tuples, cached for one import."""
    if not directory or not isinstance(kind, str):
        return []
    name = _ALIASES.get(kind, kind)
    if name not in _CLASSES:
        return []
    folder = Path(directory)
    key = (folder, name)
    if key not in cache:
        try:
            source = folder / (name + ".s3d")
            check(source.is_file() and source.resolve(strict=True).parent == folder.resolve(strict=True))
            check(0 < source.stat().st_size <= 4 * MIB)
            with tempfile.TemporaryDirectory(prefix="spp-standard-") as tmp:
                path = Path(tmp) / "device.jt"
                prepare_jt(source, path)
                model = ferrojt.JtFile(str(path))
                model.open()
                shapes = _shapes(model)
            # Retain the owning JT alongside the mesh wrappers and never
            # resolve individual mesh IDs outside their originating document.
            cache[key] = (model if shapes else None, shapes)
        except Exception:
            # A missing, unsupported or malformed optional template must not
            # invalidate other devices or the imported scene.
            cache[key] = (None, [])
    return cache[key][1]
