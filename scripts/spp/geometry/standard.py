"""Read optional Plant standard device meshes from the local BasicObjects library."""

from pathlib import Path
import re
import tempfile

import ferrojt
import numpy as np

from structure import MIB, check, prepare_jt


_ALIASES = {
    "SingleProc": "Station", "ParallelProc": "ParallelStation",
    "Assembly": "AssemblyStation", "Dismantle": "DismantleStation", "Line": "Conveyor",
}


def _shapes(model, textures, *, default_pose=False):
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
        if textures and node.id in textures:
            surface = {**(surface or {}), "texture": textures[node.id]}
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
        children = list(node)
        if default_pose and len(children) > 1:
            # Some stock models store a default mesh alongside one named group
            # per animation key frame. A static exhibit shows a single pose.
            names = [getattr(child, 'name', '') for child in children]
            if names.count('default') == 1 and all(
                    name == 'default' or re.fullmatch(r'[A-Za-z_]+[0-9]+', name or '') for name in names):
                children = [children[names.index('default')]]
        for child in children:
            if child is not None:
                visit(child, matrix, surface, depth + 1)
        ancestry.remove(node.id)

    root = model.root()
    if root is not None:
        visit(root, np.eye(4), None, 0)
    return shapes


def catalog(directory):
    """Enumerate local installation files. A model can only select an exact key."""
    if not directory:
        return {}
    folder = Path(directory)
    try:
        parent = folder.resolve(strict=True)
        result = {}
        for file in folder.glob("*.s3d"):
            if not re.fullmatch(r"[A-Za-z][A-Za-z0-9_]{0,63}", file.stem):
                continue
            try:
                if (not file.is_symlink() and file.is_file() and file.resolve(strict=True).parent == parent
                        and 0 < file.stat().st_size <= 4 * MIB):
                    result[file.stem] = file
            except OSError:
                continue
        return result
    except OSError:
        return {}


def template(directory, kind, cache):
    if not directory or not isinstance(kind, str):
        return None
    folder = Path(directory)
    key = (folder, None)
    name = _ALIASES.get(kind, kind)
    if key not in cache:
        cache[key] = catalog(directory), set()
    sources, missing = cache[key]
    # A late installation or replacement can share the directory's time stamp
    # on Windows. Retry each miss once, bounding scans for unknown type names.
    if name not in sources and name not in missing and len(missing) < 128:
        sources.update(catalog(directory))
        missing.add(name)
    return sources.get(name)


def standard_shapes(directory, kind, cache):
    """Get (local Z-up matrix, JT mesh, material) tuples, cached for one import."""
    source = template(directory, kind, cache)
    if not source:
        return []
    key = (source.parent, source.stem)
    if key not in cache:
        try:
            check(0 < source.stat().st_size <= 4 * MIB and not source.is_symlink())
            check(source.resolve(strict=True).parent == source.parent.resolve(strict=True))
            with tempfile.TemporaryDirectory(prefix="spp-standard-") as tmp:
                path = Path(tmp) / "device.jt"
                textures = prepare_jt(source, path)
                model = ferrojt.JtFile(str(path))
                model.open()
                shapes = _shapes(model, textures, default_pose=True)
            # Retain the owning JT alongside the mesh wrappers and never
            # resolve individual mesh IDs outside their originating document.
            cache[key] = (model if shapes else None, shapes)
        except Exception:
            # A missing, unsupported or malformed optional template must not
            # invalidate other devices or the imported scene.
            cache[key] = (None, [])
    return cache[key][1]
