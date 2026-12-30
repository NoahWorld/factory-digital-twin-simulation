"""Offline smoke test of each installed Plant 3D template, without copying the library."""

import argparse
from collections import Counter
import json
from pathlib import Path
import struct
import tempfile

from components import Components
from extrusion import read_paths
from mesh import write_glb
from standard import catalog, standard_shapes
from structure import check, MIB


class Group(list):
    """A single placement in an otherwise empty frame, as in a Plant JT file."""
    matrix = None
    mesh_ids = ()
    translation = (0., 0., 0.)

    def __init__(self, key, *children):
        super().__init__(children)
        self.id = key

    def material(self):
        return None


class Profile:
    def __init__(self, path):
        self.items = read_paths(path)

    def lookup(self, name, position):
        return self.items[0] if len(self.items) == 1 else None

    def bindings(self, *args):
        return {}


def probe(folder, path, target, cache):
    kind = path.stem
    obj = dict(id='n1', name=kind, type=kind, position=[0, 0, 0])
    frame = dict(objects=[obj])
    components = Components(frame, 1, Profile(path), folder, cache)
    native = standard_shapes(folder, kind, cache)
    # Frame templates are normally preserved by the JT traversal of the SPP.
    # Exercise the exact same primitive, transform and material writer here.
    root = Group(1, Group(2, Group(3)))
    meshes = {i: mesh for i, (_, mesh, _) in enumerate(native)}
    if native:
        # Emit each template part at its native local transform.
        for i, (matrix, _, material) in enumerate(native):
            part = Group(i+4)
            part.mesh_ids = (i,)
            part.matrix = matrix.T.ravel()
            part.material = lambda m=material: m
            root[0][0].append(part)
    size, linked = write_glb(root, {(0., 0., 0.): 'n1'}, meshes, target, 64*MIB, components=components)
    with target.open('rb') as source:
        magic, version, length, count, chunk = struct.unpack('<4sIIII', source.read(20))
        check((magic, version, length, chunk) == (b'glTF', 2, size, 0x4e4f534a))
        doc = json.loads(source.read(count))
        check(linked == 1 and doc['nodes'] and doc['meshes'])
        check(source.seek(0, 2) == size)
    faces = sum(doc['accessors'][p['indices']]['count']//3
                for m in doc['meshes'] for p in m['primitives'])
    check(faces > 0)
    return dict(kind=kind, representation=components.result['n1'], triangles=faces, glbBytes=size)


def audit(folder):
    available = catalog(folder)
    cache, rows = {}, []
    with tempfile.TemporaryDirectory(prefix='plant-audit-') as tmp:
        for path in sorted(folder.glob('*.s3d')):
            try:
                check(path.stem in available)
                rows.append(probe(folder, path, Path(tmp)/(path.stem+'.glb'), cache))
            except Exception as error:
                rows.append(dict(kind=path.stem, representation='unresolved', error=type(error).__name__))
    return dict(templates=len(rows), counts=Counter(row['representation'] for row in rows), components=rows)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('library', type=Path)
    parser.add_argument('report', type=Path)
    args = parser.parse_args()
    result = audit(args.library)
    args.report.write_text(json.dumps(result, ensure_ascii=False, indent=2), 'utf8')
    print(result['templates'], dict(result['counts']))
    if not result['templates'] or result['counts'].get('unresolved'):
        raise SystemExit(1)
