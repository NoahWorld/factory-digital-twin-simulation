"""Static GLB writer. Keep nested transforms, repeated instances and material overrides."""

import json
import struct

import numpy as np

from structure import check, xyz


def write_glb(root, bindings, meshes, target, limit, ground=None, standard=None, masks=None):
    too_large = "框架三维数据超出预览上限。"
    invalid = "框架含无效或不完整的三维网格。"
    gltf = dict(asset={"version": "2.0"}, scene=0, scenes=[{"nodes": []}],
                nodes=[], buffers=[], bufferViews=[], accessors=[], materials=[], meshes=[])
    if ground:
        gltf["scenes"][0]["extras"] = {"plantGround": ground}
    buffer = bytearray()
    materials, geometry, variants = {}, {}, {}
    ancestry, linked = set(), set()
    visited = triangles = 0

    def accessor(array, kind, component):
        array = np.ascontiguousarray(array)
        check(len(buffer) + array.nbytes < limit, too_large)
        index = len(gltf["accessors"])
        item = dict(bufferView=len(gltf["bufferViews"]), componentType=component,
                    count=len(array), type=kind)
        if kind == "VEC3":
            check(np.isfinite(array).all(), invalid)
            item.update(min=array.min(axis=0).tolist(), max=array.max(axis=0).tolist())
        gltf["bufferViews"].append(dict(buffer=0, byteOffset=len(buffer), byteLength=array.nbytes))
        buffer.extend(memoryview(array).cast("B"))
        buffer.extend(bytes(-len(buffer) % 4))
        gltf["accessors"].append(item)
        return index

    def primitive(mesh):
        arrays = mesh.arrays()
        vertices = np.asarray(arrays["vertices"], dtype="<f4")
        faces = np.asarray(arrays["indices"]).reshape(-1)
        check(vertices.ndim == 2 and vertices.shape[1] == 3 and 0 < len(vertices), invalid)
        check(faces.dtype.kind in "iu" and len(faces) == mesh.triangle_count * 3
              and faces.min() >= 0 and faces.max() < len(vertices), invalid)
        attributes = {"POSITION": accessor(vertices, "VEC3", 5126)}
        normals = arrays.get("normals")
        if normals is not None and len(normals):
            normals = np.asarray(normals, dtype="<f4")
            check(normals.shape == vertices.shape, invalid)
            attributes["NORMAL"] = accessor(normals, "VEC3", 5126)
        small = len(vertices) <= 65535
        indices = accessor(faces.astype("<u2" if small else "<u4"), "SCALAR", 5123 if small else 5125)
        return dict(attributes=attributes, indices=indices)

    def material(source):
        color = np.asarray((source or {}).get("diffuse", [.72, .75, .78, 1]), dtype=float)
        check(color.shape in ((3,), (4,)) and np.isfinite(color).all(), invalid)
        rgba = tuple(np.clip(color, 0, 1).tolist())
        if len(rgba) == 3:
            rgba += (1.0,)
        if rgba not in materials:
            materials[rgba] = len(materials)
            pbr = dict(baseColorFactor=[v ** 2.2 for v in rgba[:3]] + [rgba[3]],
                       metallicFactor=0, roughnessFactor=.72)
            gltf["materials"].append(dict(doubleSided=True, alphaMode="BLEND" if rgba[3] < .99 else "OPAQUE",
                                          pbrMetallicRoughness=pbr))
        return materials[rgba]

    def emit(mid, mesh, surface, world, device_id):
        nonlocal triangles
        if not mesh.triangle_count:
            return
        triangles += mesh.triangle_count
        check(triangles <= 30000000 and len(gltf["nodes"]) < 100000, too_large)
        if mid not in geometry:
            geometry[mid] = primitive(mesh)
        key = mid, material(surface)
        if key not in variants:
            variants[key] = len(variants)
            gltf["meshes"].append({"primitives": [dict(geometry[mid], material=key[1])]})
        extras = {}
        if device_id is not None:
            linked.add(device_id)
            extras["deviceId"] = device_id
        gltf["scenes"][0]["nodes"].append(len(gltf["nodes"]))
        gltf["nodes"].append(dict(mesh=variants[key], matrix=world.T.ravel().tolist(), extras=extras))

    def flat_symbol(first):
        # Only supplement an actual horizontal 2D symbol on the Plant floor.
        # Test every primitive's transformed Y range, not just the first face.
        if first == len(gltf["nodes"]):
            return False
        low, high = float("inf"), -float("inf")
        for obj in gltf["nodes"][first:]:
            primitive = gltf["meshes"][obj["mesh"]]["primitives"][0]
            bounds = gltf["accessors"][primitive["attributes"]["POSITION"]]
            up = np.array(obj["matrix"]).reshape(4, 4)[:, 1]
            a, b = up[:3] * bounds["min"], up[:3] * bounds["max"]
            low = min(low, np.minimum(a, b).sum() + up[3])
            high = max(high, np.maximum(a, b).sum() + up[3])
            if high - low > .05:
                return False
        return True

    def visit(node, world, device_id=None, inherited=None, depth=0, mask=None):
        nonlocal visited
        visited += 1
        check(depth <= 128 and visited <= 500000 and node.id not in ancestry,
              "三维场景层次过深、过大或存在循环引用。")
        ancestry.add(node.id)
        # Ignore the selected frame's placement in its parent. All COM positions
        # are relative to this frame, including equipment in a subassembly.
        if depth and node.matrix is not None:
            world = world @ np.asarray(node.matrix).reshape(4, 4).T
            check(np.isfinite(world).all(), invalid)
        if depth == 2:
            device_id = bindings.get(xyz(node.translation))
        first = len(gltf["nodes"])
        surface = node.material() or inherited
        for mid in node.mesh_ids:
            check(mid in meshes, invalid)
            emit(mid, meshes[mid], surface, world, device_id)
        # A JT Instance references a Part by ID, outside its ordinary children.
        # Visit the target for each placement, preserving this instance's pose,
        # colour and device binding. The same recursion/triangle budgets apply.
        if getattr(node, "class_name", None) == "Instance":
            target_node = node.instance_target()
            check(target_node is not None, invalid)
            visit(target_node, world, device_id, surface, depth + 1)
        # Plant stores a group's children in GraphicGroupNames order. Hide a
        # group only for a verified owner and an exact match of group counts.
        use_mask = (isinstance(mask, str) and len(mask) == len(node)
                    and set(mask) <= {"0", "1"})
        for index, child in enumerate(node):
            if child is None or (use_mask and mask[index] == "0"):
                continue
            child_mask = None
            if masks and depth == 0 and index == 0:
                child_mask = masks.get("root")
            elif masks and depth == 2 and device_id and len(node) == 1:
                child_mask = masks.get(device_id)
            visit(child, world, device_id, surface, depth + 1, child_mask)
        ancestry.remove(node.id)
        if depth == 2 and standard and device_id is not None and flat_symbol(first):
            kind, shapes = standard(device_id)
            for transform, mesh, surface in shapes:
                # JT mesh identifiers are local to the template file.
                emit((kind, mesh.id), mesh, surface, world @ transform, device_id)

    # Plant uses Z up. Three.js and glTF use Y up.
    visit(root, np.array([[1., 0, 0, 0], [0, 0, 1, 0], [0, -1, 0, 0], [0, 0, 0, 1]]))
    check(buffer, "已定位框架，但没有可导出的三角网格。")
    gltf["buffers"].append({"byteLength": len(buffer)})
    metadata = json.dumps(gltf, separators=(",", ":"), allow_nan=False).encode()
    metadata += b" " * (-len(metadata) % 4)
    size = 28 + len(metadata) + len(buffer)
    check(size <= limit, too_large)
    with target.open("xb") as out:
        out.write(struct.pack("<4sIIII", b"glTF", 2, size, len(metadata), 0x4E4F534A))
        out.write(metadata)
        out.write(struct.pack("<II", len(buffer), 0x004E4942))
        out.write(buffer)
    return size, len(linked)
