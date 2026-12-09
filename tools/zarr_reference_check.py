#!/usr/bin/env python3
"""zarr_reference_check.py

PDL::IO::Zarr 開発用。Python の zarr(v3)を「正解」として使い、
make_zarr_testdata_eeg.pl が出力した <prefix>.raw / <prefix>.json と照合する。

  make    : raw から基準の Zarr を作り、サイズ・ファイル数・30 秒窓の読み出し時間を測る
            (PDL::IO::Zarr の「読み込み」テスト用の入力になる)
  verify  : 別に作られた Zarr(例: PDL::IO::Zarr が書いたもの)を開き、raw と完全一致するか、
            メタデータ(zarr.json)が仕様どおり読めるかを確かめる
            (PDL::IO::Zarr の「書き込み」テスト用)

使い方:
  python3.14 zarr_reference_check.py make   eeg_test                      # 10 秒チャンク
  python3.14 zarr_reference_check.py make   eeg_test --chunk-sec 10 --shard-sec 600 --out eeg_test.shard.zarr
  python3.14 zarr_reference_check.py make   eeg_test --codec gzip --out eeg_test.gzip.zarr   # zstd 以外で
  python3.14 zarr_reference_check.py verify eeg_test path/to/pdl_written.zarr

--codec は zstd(既定、zarr の既定と同じ ZstdCodec(level=0))・gzip(GzipCodec(level=5))・none(圧縮なし)。
"""
import argparse, json, os, sys, time
import numpy as np
import zarr


def load_raw(prefix):
    with open(prefix + '.json') as f:
        meta = json.load(f)
    dt = np.dtype(meta['dtype']).newbyteorder('<' if meta['endian'] == 'little' else '>')
    x = np.fromfile(prefix + '.raw', dtype=dt).reshape(meta['c_shape'])
    return meta, x


def tree_stats(path):
    nfiles = nbytes = 0
    for root, _, files in os.walk(path):
        for fn in files:
            nfiles += 1
            nbytes += os.path.getsize(os.path.join(root, fn))
    return nfiles, nbytes


def window_check(z, x, fs, sec=30.0):
    n = x.shape[0]
    w = int(fs * sec)
    s = max(0, n // 2 - w // 2)
    t = time.perf_counter()
    got = z[s:s + w, :]
    dt = time.perf_counter() - t
    return s, w, dt, np.array_equal(got, x[s:s + w])


def cmd_make(a):
    meta, x = load_raw(a.prefix)
    fs = meta['fs']
    out = a.out or (a.prefix + '.zarr')
    chunks = (int(a.chunk_sec * fs), x.shape[1])
    shards = (int(a.shard_sec * fs), x.shape[1]) if a.shard_sec else None
    t = time.perf_counter()
    z = zarr.create_array(
        out, shape=x.shape, dtype=x.dtype, chunks=chunks, shards=shards,
        compressors={'zstd': zarr.codecs.ZstdCodec(level=0), 'gzip': zarr.codecs.GzipCodec(level=5),
                     'none': None}[a.codec],
        dimension_names=tuple(meta['dim_names_c']),
        attributes={'sampling_rate_hz': fs, 'source': meta['generator'], 'seed': meta['seed']},
        overwrite=True)
    z[:] = x
    tw = time.perf_counter() - t
    nf, nb = tree_stats(out)
    z = zarr.open_array(out, mode='r')
    s, w, tr, ok = window_check(z, x, fs)
    print(f'{out}: write {tw:.2f}s  {nb/1e6:.1f} MB (raw {x.nbytes/1e6:.1f} MB)  files {nf}')
    print(f'chunks {chunks}  shards {shards}')
    print(f'30 s window [{s}:{s+w}] read {tr*1e3:.2f} ms  equal={ok}')
    print(z.info)


def cmd_verify(a):
    meta, x = load_raw(a.prefix)
    z = zarr.open_array(a.zarr, mode='r')
    print(json.dumps(z.metadata.to_dict(), indent=2, default=str))
    problems = []
    if tuple(z.shape) != tuple(x.shape):
        problems.append(f'shape {z.shape} != {x.shape}')
    if np.dtype(z.dtype) != np.dtype(meta['dtype']):
        problems.append(f'dtype {z.dtype} != {meta["dtype"]}')
    if not problems:
        s, w, tr, ok = window_check(z, x, meta['fs'])
        if not ok:
            problems.append(f'30 s window [{s}:{s+w}] differs')
        if not np.array_equal(z[:], x):
            problems.append('full array differs')
    print('OK' if not problems else 'NG: ' + '; '.join(problems))
    sys.exit(1 if problems else 0)


p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
sp = p.add_subparsers(dest='cmd', required=True)
m = sp.add_parser('make');   m.add_argument('prefix'); m.add_argument('--out')
m.add_argument('--chunk-sec', type=float, default=10.0); m.add_argument('--shard-sec', type=float)
m.add_argument('--codec', choices=['zstd', 'gzip', 'none'], default='zstd')
v = sp.add_parser('verify'); v.add_argument('prefix'); v.add_argument('zarr')
a = p.parse_args()
{'make': cmd_make, 'verify': cmd_verify}[a.cmd](a)
