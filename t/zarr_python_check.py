#!/usr/bin/env python3
"""t/04_python_reads.t から呼ばれる。PDL::IO::Zarr が書いた配列を Python の zarr で開き、
Perl が同じ ndarray から書き出した <name>.raw(C 順・リトルエンディアン)と全要素で比べる。

  python3 zarr_python_check.py DIR      # DIR/manifest.json の各配列について 'ok <name>' か 'not ok <name> <理由>'
"""
import json, os, sys
import numpy as np
import zarr

d = sys.argv[1]
man = json.load(open(os.path.join(d, 'manifest.json')))
for c in man:
    name = c['name']
    try:
        z = zarr.open_array(os.path.join(d, name + '.zarr'), mode='r')
        want = np.fromfile(os.path.join(d, name + '.raw'),
                           dtype=np.dtype(c['dtype']).newbyteorder('<')).reshape(c['c_shape'])
        got = np.asarray(z[...])
        why = []
        if list(z.shape) != c['c_shape']:
            why.append(f'shape {list(z.shape)}')
        if np.dtype(got.dtype).newbyteorder('=') != np.dtype(c['dtype']):
            why.append(f'dtype {got.dtype}')
        if not why and not np.array_equal(got, want, equal_nan=got.dtype.kind in 'fc'):
            why.append('values differ')
        if 'window' in c:
            (a, b), = [c['window']]
            if not np.array_equal(np.asarray(z[a:b]), want[a:b], equal_nan=got.dtype.kind in 'fc'):
                why.append('window differs')
        if 'dimension_names' in c and list(z.metadata.dimension_names or []) != c['dimension_names']:
            why.append(f'dimension_names {z.metadata.dimension_names}')
        if 'attributes' in c and dict(z.attrs) != c['attributes']:
            why.append(f'attributes {ascii(dict(z.attrs))}')
        print(('not ok ' + name + ' ' + '; '.join(why)) if why else 'ok ' + name)
    except Exception as e:
        print(f'not ok {name} {type(e).__name__}: {e}')
