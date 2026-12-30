#!/usr/bin/env python3
"""Blue Splat: refine ARKit camera poses with COLMAP bundle adjustment, staying in the ARKit frame.

Usage: colmap-refine.py <dataset ns dir> <out dataset dir> [--work DIR]
  The dataset is a worker-prepared capture: transforms.json (training views) + transforms_val.json
  (control views), images/, depth/, init.ply. The output dataset has the same files (symlinked) and the
  same frame lists with refined poses.
Steps: SIFT per image (each frame keeps its own ARKit intrinsics, fixed) -> match pairs chosen from the
ARKit poses (near and looking the same way, plus capture neighbours) -> triangulate with the ARKit poses
-> bundle adjustment of the poses -> similarity alignment back to the ARKit camera centres (so the LiDAR
seed and RoomPlan walls still line up) -> write transforms with the refined poses.
Pure stdlib (no numpy). COLMAP (BSD-3) must be on PATH.
"""
import json, math, os, sqlite3, subprocess, sys, time

def run(args, log):
    t = time.time()
    r = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    open(log, 'a').write(f"$ {' '.join(args)}\n{r.stdout}\n")
    if r.returncode:
        sys.exit(f"failed: {args[1]} (see {log})")
    return time.time() - t

def mat_mul(a, b):
    return [[sum(a[i][k] * b[k][j] for k in range(len(b))) for j in range(len(b[0]))] for i in range(len(a))]

def transpose(m):
    return [list(r) for r in zip(*m)]

def rot_to_quat(R):
    tr = R[0][0] + R[1][1] + R[2][2]
    if tr > 0:
        s = math.sqrt(tr + 1.0) * 2; w = 0.25 * s
        x = (R[2][1] - R[1][2]) / s; y = (R[0][2] - R[2][0]) / s; z = (R[1][0] - R[0][1]) / s
    elif R[0][0] > R[1][1] and R[0][0] > R[2][2]:
        s = math.sqrt(1.0 + R[0][0] - R[1][1] - R[2][2]) * 2; w = (R[2][1] - R[1][2]) / s
        x = 0.25 * s; y = (R[0][1] + R[1][0]) / s; z = (R[0][2] + R[2][0]) / s
    elif R[1][1] > R[2][2]:
        s = math.sqrt(1.0 + R[1][1] - R[0][0] - R[2][2]) * 2; w = (R[0][2] - R[2][0]) / s
        x = (R[0][1] + R[1][0]) / s; y = 0.25 * s; z = (R[1][2] + R[2][1]) / s
    else:
        s = math.sqrt(1.0 + R[2][2] - R[0][0] - R[1][1]) * 2; w = (R[1][0] - R[0][1]) / s
        x = (R[0][2] + R[2][0]) / s; y = (R[1][2] + R[2][1]) / s; z = 0.25 * s
    return [w, x, y, z]

def quat_to_rot(q):
    w, x, y, z = q
    return [[1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
            [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
            [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)]]

FLIP = [[1, 0, 0], [0, -1, 0], [0, 0, -1]]   # OpenGL camera (ARKit) <-> OpenCV camera (COLMAP)

def c2w_gl_to_colmap(m):
    R_c2w = mat_mul([r[:3] for r in m[:3]], FLIP)
    C = [m[0][3], m[1][3], m[2][3]]
    R = transpose(R_c2w)
    t = [-sum(R[i][k] * C[k] for k in range(3)) for i in range(3)]
    return rot_to_quat(R), t, C

def colmap_to_c2w_gl(q, t):
    R = quat_to_rot(q)
    Rt = transpose(R)
    C = [-sum(Rt[i][k] * t[k] for k in range(3)) for i in range(3)]
    R_gl = mat_mul(Rt, FLIP)
    return [[R_gl[0][0], R_gl[0][1], R_gl[0][2], C[0]], [R_gl[1][0], R_gl[1][1], R_gl[1][2], C[1]],
            [R_gl[2][0], R_gl[2][1], R_gl[2][2], C[2]], [0.0, 0.0, 0.0, 1.0]], C

def fwd(m):
    return [-m[0][2], -m[1][2], -m[2][2]]

def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    src, dst = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
    work = sys.argv[sys.argv.index('--work') + 1] if '--work' in sys.argv else dst + '-colmap'
    os.makedirs(work, exist_ok=True); os.makedirs(dst, exist_ok=True)
    log = os.path.join(work, 'colmap.log'); open(log, 'w').close()
    T0 = time.time()
    lists = {}
    for f in ('transforms.json', 'transforms_val.json'):
        p = os.path.join(src, f)
        if os.path.exists(p):
            lists[f] = json.load(open(p))
    frames = [fr for f in lists for fr in lists[f]['frames']]
    by_name = {os.path.basename(fr['file_path']): fr for fr in frames}
    names = sorted(by_name)
    with open(os.path.join(work, 'images.txt.list'), 'w') as fh:
        fh.write('\n'.join(names) + '\n')
    fx = sum(by_name[n]['fl_x'] for n in names) / len(names)
    first = by_name[names[0]]

    db = os.path.join(work, 'database.db')
    if os.path.exists(db):
        os.rename(db, db + f'.prev-{int(time.time())}')
    imgdir = os.path.join(src, 'images')
    te = run(['colmap', 'feature_extractor', '--database_path', db, '--image_path', imgdir,
              '--image_list_path', os.path.join(work, 'images.txt.list'),
              '--ImageReader.camera_model', 'PINHOLE', '--ImageReader.single_camera_per_image', '1',
              '--ImageReader.camera_params', f"{fx},{fx},{first['cx']},{first['cy']}",
              '--FeatureExtraction.use_gpu', '0', '--FeatureExtraction.max_image_size', '1600',
              '--SiftExtraction.max_num_features', '6000'], log)

    con = sqlite3.connect(db)
    ids = {name: (iid, cid) for iid, name, cid in con.execute('SELECT image_id, name, camera_id FROM images')}
    con.close()

    # match pairs from the ARKit poses: within 2.5 m and < 75 deg apart (nearest 30), plus +-8 capture neighbours
    pairs = set()
    cen = {n: [by_name[n]['transform_matrix'][i][3] for i in range(3)] for n in names}
    dirs = {n: fwd(by_name[n]['transform_matrix']) for n in names}
    for i, a in enumerate(names):
        cand = []
        for b in names:
            if b == a:
                continue
            d = math.dist(cen[a], cen[b])
            cosang = sum(x * y for x, y in zip(dirs[a], dirs[b]))
            if d < 2.5 and cosang > math.cos(math.radians(75)):
                cand.append((d, b))
        for _, b in sorted(cand)[:30]:
            pairs.add(tuple(sorted((a, b))))
        for k in range(1, 9):
            if i + k < len(names):
                pairs.add((a, names[i + k]))
    with open(os.path.join(work, 'pairs.txt'), 'w') as fh:
        fh.write('\n'.join(f'{a} {b}' for a, b in sorted(pairs)) + '\n')
    tm = run(['colmap', 'matches_importer', '--database_path', db, '--match_list_path', os.path.join(work, 'pairs.txt'),
              '--match_type', 'pairs', '--FeatureMatching.use_gpu', '0'], log)

    # input model: ARKit poses, each image with its own exact intrinsics
    inm = os.path.join(work, 'arkit'); os.makedirs(inm, exist_ok=True)
    with open(os.path.join(inm, 'cameras.txt'), 'w') as cf, open(os.path.join(inm, 'images.txt'), 'w') as imf:
        for n in names:
            iid, cid = ids[n]; fr = by_name[n]
            cf.write(f"{cid} PINHOLE {fr['w']} {fr['h']} {fr['fl_x']} {fr['fl_y']} {fr['cx']} {fr['cy']}\n")
            q, t, _ = c2w_gl_to_colmap(fr['transform_matrix'])
            imf.write(f"{iid} {q[0]} {q[1]} {q[2]} {q[3]} {t[0]} {t[1]} {t[2]} {cid} {n}\n\n")
    open(os.path.join(inm, 'points3D.txt'), 'w').close()

    tri, ba, ali, txt = (os.path.join(work, d) for d in ('tri', 'ba', 'aligned', 'txt'))
    for d in (tri, ba, ali, txt):
        os.makedirs(d, exist_ok=True)
    tt = run(['colmap', 'point_triangulator', '--database_path', db, '--image_path', imgdir,
              '--input_path', inm, '--output_path', tri, '--refine_intrinsics', '0'], log)
    tb = run(['colmap', 'bundle_adjuster', '--input_path', tri, '--output_path', ba,
              '--BundleAdjustment.refine_focal_length', '0', '--BundleAdjustment.refine_principal_point', '0',
              '--BundleAdjustment.refine_extra_params', '0'], log)
    # back to the ARKit frame: similarity on camera centres
    with open(os.path.join(work, 'ref_centres.txt'), 'w') as fh:
        for n in names:
            fh.write(f"{n} {cen[n][0]} {cen[n][1]} {cen[n][2]}\n")
    ta = run(['colmap', 'model_aligner', '--input_path', ba, '--output_path', ali, '--ref_images_path',
              os.path.join(work, 'ref_centres.txt'), '--ref_is_gps', '0', '--alignment_type', 'custom',
              '--alignment_max_error', '0.05'], log)
    run(['colmap', 'model_converter', '--input_path', ali, '--output_path', txt, '--output_type', 'TXT'], log)

    # A frame with few triangulated observations is barely constrained: BA can move it wrongly
    # (cap-20261214-1951: 4-5 observations, moved 10-14 cm / 2 deg, control PSNR 27.8 -> 18.0).
    # Such frames keep their ARKit pose.
    MIN_OBS = 60
    refined, kept_arkit = {}, []
    lines = [l for l in open(os.path.join(txt, 'images.txt')) if not l.startswith('#')]
    for k in range(0, len(lines) - 1, 2):
        p = lines[k].split()
        if len(p) < 10:
            continue
        pts = lines[k + 1].split()
        obs = sum(1 for i in range(2, len(pts), 3) if pts[i] != '-1')
        if obs < MIN_OBS:
            m = by_name[p[9]]['transform_matrix']
            refined[p[9]] = ([list(r) for r in m], [m[0][3], m[1][3], m[2][3]])
            kept_arkit.append(p[9])
            continue
        q = [float(v) for v in p[1:5]]; t = [float(v) for v in p[5:8]]
        refined[p[9]] = colmap_to_c2w_gl(q, t)
    moved, turned = [], []
    for n, (m, C) in refined.items():
        old = by_name[n]['transform_matrix']
        moved.append(math.dist(C, cen[n]) * 100)
        a, b = fwd(old), fwd(m)
        turned.append(math.degrees(math.acos(max(-1, min(1, sum(x * y for x, y in zip(a, b)))))))
    moved.sort(); turned.sort()
    q = lambda v, p: v[int((len(v) - 1) * p)] if v else float('nan')

    for f, j in lists.items():
        out = dict(j)
        out['frames'] = []
        for fr in j['frames']:
            n = os.path.basename(fr['file_path'])
            if n in refined:
                fr = dict(fr); fr['transform_matrix'] = refined[n][0]; out['frames'].append(fr)
        json.dump(out, open(os.path.join(dst, f), 'w'))
    for d in ('images', 'depth', 'init.ply', 'room.json'):
        s, t = os.path.join(src, d), os.path.join(dst, d)
        if os.path.exists(s) and not os.path.exists(t):
            os.symlink(s, t)
    stats = analyzer(ali, log)
    report = {
        'images': len(names), 'registered': len(refined), 'pairs': len(pairs),
        'refined': len(refined) - len(kept_arkit), 'keptArkit': len(kept_arkit), 'minObs': MIN_OBS,
        'moved_cm': {'median': round(q(moved, .5), 2), 'p90': round(q(moved, .9), 2), 'max': round(q(moved, 1), 2)},
        'turned_deg': {'median': round(q(turned, .5), 3), 'p90': round(q(turned, .9), 3), 'max': round(q(turned, 1), 3)},
        'seconds': {'extract': round(te), 'match': round(tm), 'triangulate': round(tt), 'ba': round(tb), 'align': round(ta),
                    'total': round(time.time() - T0)},
        'analyzer': stats,
    }
    json.dump(report, open(os.path.join(dst, 'colmap-refine.json'), 'w'), indent=1)
    print(json.dumps(report))

def analyzer(model, log):
    r = subprocess.run(['colmap', 'model_analyzer', '--path', model], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    out = {}
    for l in r.stdout.splitlines():
        for key in ('Registered images', 'Points', 'Mean reprojection error', 'Mean track length', 'Mean observations per image'):
            if key in l:
                out[key] = l.split(':')[-1].strip()
    return out

if __name__ == '__main__':
    main()
