#!/usr/bin/env python3
"""hdf5_reference_check.py

PDL::IO::Zarr と HDF5 を比べるための、h5py 側。make_zarr_testdata_eeg.pl が出力した
<prefix>.raw / <prefix>.json を、h5py で 3 通りの HDF5 に書き、大きさ・書き込みの時間・
全体と 30 秒窓の読み出しの時間(どちらもファイルを開くところから)を測り、raw と全要素で照合する。

  <prefix>.h5py_gzip.h5     チャンク(10 秒 × 全チャンネル)+ gzip(level 5。Zarr の GzipCodec(level=5) と同じ)
  <prefix>.h5py_chunked.h5  同じチャンクで圧縮なし
  <prefix>.h5py_contig.h5   チャンクなし(連続領域。h5py の既定)

データセットは /eeg、shape (n, nch)(C 順。PDL では (nch, n))。属性 sampling_rate_hz。
30 秒窓は zarr_pdl_check.pl と同じ位置(全体の中央)で、21 回の中央値。

使い方:
  python3 tools/hdf5_reference_check.py eeg_test
  python3 tools/hdf5_reference_check.py eeg_test --chunk-sec 10 --level 5 --repeat 21
必要: h5py、numpy
"""
import argparse, json, os, statistics, time
import numpy as np
import h5py


def load_raw(prefix):
    with open(prefix + '.json') as f:
        meta = json.load(f)
    dt = np.dtype(meta['dtype']).newbyteorder('<' if meta['endian'] == 'little' else '>')
    return meta, np.fromfile(prefix + '.raw', dtype=dt).reshape(meta['c_shape'])


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('prefix')
    ap.add_argument('--chunk-sec', type=float, default=10.0)
    ap.add_argument('--level', type=int, default=5)
    ap.add_argument('--repeat', type=int, default=21)
    a = ap.parse_args()
    meta, x = load_raw(a.prefix)
    fs = meta['fs']
    n, nch = x.shape
    w = int(30 * fs)
    s0 = max(0, n // 2 - w // 2)
    chunks = (int(a.chunk_sec * fs), nch)
    print(f'h5py {h5py.__version__}, HDF5 {h5py.version.hdf5_version}; data {x.shape} {x.dtype} {x.nbytes / 1e6:.1f} MB')
    kinds = [('h5py_gzip', dict(chunks=chunks, compression='gzip', compression_opts=a.level)),
             ('h5py_chunked', dict(chunks=chunks)),
             ('h5py_contig', dict())]
    for name, kw in kinds:
        path = f'{a.prefix}.{name}.h5'
        t = time.perf_counter()
        with h5py.File(path, 'w') as f:
            d = f.create_dataset('eeg', data=x, **kw)
            d.attrs['sampling_rate_hz'] = fs
        tw = time.perf_counter() - t
        t = time.perf_counter()
        with h5py.File(path, 'r') as f:
            full = f['eeg'][...]
            layout = f'chunks {f["eeg"].chunks} compression {f["eeg"].compression}'
        tf = time.perf_counter() - t
        # 窓は毎回ファイルを開いて読み、閉じる(HDF5 は開いたデータセットごとに展開済みのチャンクを
        # キャッシュするので、開いたまま同じ窓を読み直すと 2 回目からはキャッシュから返る)
        ts = []
        for _ in range(a.repeat):
            t = time.perf_counter()
            with h5py.File(path, 'r') as f:
                g = f['eeg'][s0:s0 + w, :]
            ts.append(time.perf_counter() - t)
        ok = np.array_equal(full, x) and np.array_equal(g, x[s0:s0 + w])
        print(f'{path}: {layout}')
        print(f'  write {tw:.2f} s  {os.path.getsize(path) / 1e6:.1f} MB  files 1  full read {tf:.3f} s  '
              f'30 s window [{s0}:{s0 + w}] open+read {statistics.median(ts) * 1e3:.2f} ms (median of {a.repeat})  equal={ok}')


main()
