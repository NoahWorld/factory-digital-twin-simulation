"""Prepare temporary WRL exhibits from the locally installed Plant template library."""

from collections import defaultdict
import json
import math
from pathlib import Path
import shutil
import sys
import tempfile

import ferrojt
import numpy as np
import olefile

from components import Shape, placement
from extrusion import read_objects, extrude
from standard import _shapes, catalog, standard_shapes
from structure import prepare_jt


SECTIONS = [
    ('物料流与加工', 'Source Station ParallelStation AssemblyStation DismantleStation Drain Buffer PlaceBuffer '
                   'Store Sorter PickAndPlace FlowControl Cycle Interface EventController'),
    ('输送与移动单元', 'Conveyor AngularConverter Converter Turntable Turnplate Track TwoLaneTrack FootPath '
                     'Transporter AGVPool Worker WorkerPool Workplace Part Container'),
    ('流体与资源', 'Pipe Tank FluidSource FluidDrain Mixer ContinuousMixer Portioner DePortioner PatchMatrix '
                 'MaterialsTable Exporter Broker Marker LockoutZone ShiftCalendar'),
    ('信息与控制', 'Method Variable DataTable DataList DataStack DataQueue TimeSequence Trigger Generator '
                 'AttributeExplorer FileLink FileInterface PythonModule Frame FrameUC'),
    ('用户界面与分析', 'Comment Display Chart Dialog Button Checkbox DropDownList HtmlReport SankeyDiagram '
                     'CostAnalyzer GanttChart LegacyGanttChart GAOptimization GASelection GASequence'),
    ('接口与扩展', 'GASetAllocation GARangeAllocation ActiveX MQTT OPCUA OPCClassic PLCSIM_Advanced SIMIT Socket '
                 'Teamcenter XMLInterface ODBC Oracle11g Oracle19c SQLite'),
]
ACCENTS = ['46cdf3', '36d5ba', '69adff', 'a4a2ff', 'ffbd63', 'f19380']


def rgb(color):
    return tuple(v / 255 for v in bytes.fromhex(color))


def write_wrl(path, surfaces):
    # WRL imports by Plant keep the file axes (Z up).
    with path.open('x', encoding='ascii') as out:
        out.write('#VRML V2.0 utf8\n')
        for color, (points, triangles) in surfaces.items():
            values = ' '.join(f'{v:.5f}' for v in color[:3])
            transparency = 1-color[3] if len(color) == 4 else 0
            out.write('Shape { appearance Appearance { material Material { diffuseColor ' + values +
                      f' transparency {transparency:.4f}' + ' } } geometry IndexedFaceSet { solid FALSE '
                      'creaseAngle 0.45 coord Coordinate { point [\n')
            for x, y, z in points:
                out.write(f'{x:.6f} {y:.6f} {z:.6f},\n')
            out.write('] } coordIndex [\n')
            for a, b, c in triangles:
                out.write(f'{a} {b} {c} -1,\n')
            out.write('] } }\n')


def exhibit(path, shapes):
    surfaces = defaultdict(lambda: ([], []))
    for matrix, mesh, material in shapes:
        arrays = mesh.arrays()
        vertices = arrays['vertices'] @ matrix[:3, :3].T + matrix[:3, 3]
        color = tuple((material or {}).get('diffuse', [.78, .85, .89]))
        points, triangles = surfaces[color]
        triangles.extend(np.asarray(arrays['indices']).reshape(-1, 3).astype(int) + len(points))
        points.extend(vertices)
    write_wrl(path, surfaces)


def static_exhibit(file, target, library):
    """Select one pose or rebuild an assembly whose paths are absent from JT."""
    shapes = []
    if file.suffix == '.psobj':
        items = [o for o in read_objects(file) if 'Origin' in o and 'position' in o]
        markers = [o for o in items if o['marker']]
        for obj in items:
            if obj['extrusion'] and obj.get('AutoGraphicsActive'):
                transform = placement(obj['position'], dict(rotation=[-math.degrees(obj.get('yaw', 0)), 0, 0, 1]))
                for vertices, faces, color in extrude(obj, obj['Width'], obj['BaseHeight']):
                    shape = Shape(vertices, faces, color)
                    shapes.append((transform, shape, shape.surface))
        if len(markers) > 1 and not shapes:
            model = standard_shapes(library, 'Marker', {})
            for marker in markers:
                transform = placement(marker['position'], {})
                shapes.extend((transform @ matrix, m, color) for matrix, m, color in model)
    elif file.suffix == '.s3d' and file.parent.name == 'Workers':
        with tempfile.TemporaryDirectory() as tmp:
            jt = Path(tmp)/'pose.jt'
            images = prepare_jt(file, jt)
            owner = ferrojt.JtFile(str(jt))
            owner.open()
            shapes = _shapes(owner, images, default_pose=True)
    if shapes:
        exhibit(target.with_suffix('.wrl'), shapes)
    return bool(shapes)


def supplements(installation, folder):
    """Transfer the stock graphic payloads, never methods from library objects."""
    standard = installation / 'StandardObjects'
    graphics = installation / '3D'
    frames = {
        'Equipment': ('机床与机械臂', []), 'Logistics': ('容器与运输设备', []),
        'Assemblies': ('标准组合对象', []), 'Facilities': ('厂房与环境素材', []),
        'People': ('人员与行走姿态', []),
    }
    for file in sorted(standard.rglob('*.psobj')):
        frames['Assemblies'][1].append(file)
    for file in sorted(graphics.rglob('*.s3d')):
        section = {'Transporters': 'Logistics', 'Containers': 'Logistics',
                   'Workers': 'People'}.get(file.parent.name, 'Equipment')
        frames[section][1].append(file)
    frames['Facilities'][1].extend(sorted(graphics.rglob('*.jt')))
    for index, (name, (title, files)) in enumerate(frames.items(), start=1):
        if not files:
            continue
        columns = round(math.sqrt(len(files)*1.6))
        if columns > 1 and len(files) % (columns-1) == 0 and len(files) % columns:
            columns -= 1
        rows = math.ceil(len(files)/columns)
        width, depth = columns*5.6+1.4, rows*5.5+3.6
        surfaces = defaultdict(lambda: ([], []))
        floor_plate(surfaces, 0, 0, -.1, width, depth, '0d1b30')
        floor_plate(surfaces, .7, -2.45, -.06, width-1.4, .075, ACCENTS[index])
        items = []
        for j, file in enumerate(files):
            if file.is_symlink() or installation.resolve() not in file.resolve().parents:
                raise ValueError('Unexpected asset path')
            key = f'Asset{index:02d}_{j+1:02d}'
            target = folder/(key+'.jt')
            if file.suffix.lower() == '.jt':
                shutil.copyfile(file, target)
            elif not static_exhibit(file, target, installation/'BasicObjects'):
                # Let Plant read older JT versions itself, then save in 2606 format.
                with olefile.OleFileIO(str(file)) as package, package.openstream('JT_Data') as src:
                    with target.open('xb') as out:
                        shutil.copyfileobj(src, out)
            left, top = .8+(j % columns)*5.6, -2.9-(j // columns)*5.5
            floor_plate(surfaces, left, top, -.055, 5.4, 5.3, '344e65')
            floor_plate(surfaces, left, top-4.26, -.03, 5.4, 1.04, '17283d')
            floor_plate(surfaces, left+.12, top-4.55, -.01, .075, .44, ACCENTS[index])
            items.append(dict(key=key, title=file.stem, x=round(left+2.7, 4), y=round(top-2.13, 4)))
        write_wrl(folder/(name+'.wrl'), surfaces)
        yield dict(name=name, title=f'{index+1:02d}    {title}      /      {len(items)}', width=width,
                   items=items, accent=ACCENTS[index])


def floor_plate(surfaces, x, y, z, w, h, color):
    vertices, faces = surfaces[rgb(color)]
    start = len(vertices)
    vertices.extend([(x, y, z), (x, y-h, z), (x+w, y-h, z), (x+w, y, z)])
    faces.extend([(start, start+1, start+2), (start, start+2, start+3)])


def prepare(library, folder, native):
    kinds = catalog(library)
    names = [name for _, items in SECTIONS for name in items.split()]
    if len(set(names)) != len(names) or set(names) != set(kinds):
        raise ValueError('Review gallery layout against the installed 2606 catalog')
    surfaces = defaultdict(lambda: ([], []))

    def plate(x, y, z, w, h, color):
        floor_plate(surfaces, x, y, z, w, h, color)

    items, headings, cache = [], [], {}
    plate(0, 0, -.1, 69, 34.8, '0d1b30')
    plate(.8, -.65, -.07, .16, 1.5, '48d8ed')
    for i, (section, members) in enumerate(SECTIONS):
        x, y = 1 + (i % 3)*22.6, -2.9 - (i // 3)*15.7
        headings.append(dict(x=x+.35, y=y-.25, text=f'{i+1:02d}    {section}', color=ACCENTS[i]))
        plate(x, y, -.08, 21.8, 15.1, '1a2c43')
        plate(x, y, -.07, 21.8, .07, ACCENTS[i])
        for j, name in enumerate(members.split()):
            left, top = x+.28+(j % 5)*4.27, y-1.45-(j // 5)*4.48
            live = name in native
            plate(left, top, -.055, 4.1, 4.26, '344e65')
            plate(left, top-3.37, -.03, 4.1, .89, '14263c')
            plate(left+.12, top-3.63, -.01, .055, .36, '55ebd2' if live else 'ffbc62')
            if not live:
                shapes = standard_shapes(library, name, cache)
                if not shapes:
                    raise ValueError('No local mesh or native instance for ' + name)
                if any((surface or {}).get('texture') for _, _, surface in shapes):
                    # Keep original image attributes on textured template plates.
                    prepare_jt(kinds[name], folder/(name+'.jt'))
                else:
                    exhibit(folder/(name+'.wrl'), shapes)
            items.append(dict(kind=name, x=round(left+2.05, 4), y=round(top-1.69, 4), native=live))
    # Plant places imported geometry about its file origin.
    write_wrl(folder/'GalleryFloor.wrl', surfaces)
    plan = dict(items=items, headings=headings, extras=list(supplements(library.parent, folder)))
    (folder/'plan.json').write_text(json.dumps(plan, ensure_ascii=False), 'utf8')


if __name__ == '__main__':
    prepare(Path(sys.argv[1]), Path(sys.argv[2]), set(sys.argv[3].split(',')))
