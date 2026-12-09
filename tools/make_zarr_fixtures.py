#!/usr/bin/env python3
"""make_zarr_fixtures.py

PDL::IO::Zarr のテスト(t/)で読む小さな Zarr v3 の配列を、Python の zarr(正解)で作る。
実装(Perl)のコードは見ずに、zarr-python の API だけから作る(実装と同じ誤りで一致しないように)。

出力(既定は t/data/):
  <name>.zarr/      zarr-python が書いた配列
  <name>.raw        その配列を zarr-python で読んだ値。C 順・リトルエンディアンの生バイト
                    (書いていない領域は fill_value)
  fixtures.json     各配列の name・dtype・shape(C 順)・chunks・codecs の説明・fill_value

使い方:
  python3 tools/make_zarr_fixtures.py            # t/data に作る
  python3 tools/make_zarr_fixtures.py --out DIR
必要: zarr 3.x、numcodecs、crc32c(Crc32cCodec が使う)
"""
import argparse, json, os, shutil
import numpy as np
import zarr
from zarr.codecs import BytesCodec, GzipCodec, ZstdCodec, Crc32cCodec, TransposeCodec, ShardingCodec

ALL_DTYPES = ['bool', 'int8', 'uint8', 'int16', 'uint16', 'int32', 'uint32',
              'int64', 'uint64', 'float32', 'float64', 'complex64', 'complex128']


def sample(dtype, shape):
    """dtype ごとの、端の値(最小・最大、NaN・inf)を含む決まった値の配列(C 順)。"""
    n = int(np.prod(shape))
    k = np.arange(n)
    dt = np.dtype(dtype)
    if dt == np.bool_:
        x = (k * 7 % 3 == 0)
    elif dt.kind in 'iu':
        info = np.iinfo(dt)
        x = (k * 37 - 11 * (dt.kind == 'i') * n // 2) % (int(info.max) + 1 if dt.itemsize < 8 else 1 << 31)
        x = x.astype(dt)
        x[0], x[-1] = info.min, info.max
    elif dt.kind == 'f':
        x = (k - n / 2) * 0.37
        x = x.astype(dt)
        x[1], x[2], x[3] = np.nan, np.inf, -np.inf
    else:  # complex
        x = ((k - n / 2) * 0.25 + 1j * (k * 0.5 - 3)).astype(dt)
        x[1] = complex(np.nan, 1.0)
    return np.asarray(x, dtype=dt).reshape(shape)


def make(out, name, x, chunks, cases, desc, **kw):
    path = os.path.join(out, name + '.zarr')
    z = zarr.create_array(path, shape=x.shape, dtype=x.dtype, chunks=chunks, overwrite=True, **kw)
    region = desc.pop('region', None)
    if region is None:
        z[...] = x
    else:
        for sl in region:
            idx = tuple(slice(a, b) for a, b in sl)
            z[idx] = x[idx]
    got = np.asarray(zarr.open_array(path, mode='r')[...])
    with open(os.path.join(out, name + '.raw'), 'wb') as f:
        f.write(got.astype(got.dtype.newbyteorder('<')).tobytes())
    meta = json.load(open(os.path.join(path, 'zarr.json')))
    codecs = [c['name'] for c in meta['codecs']]
    case = dict(name=name, dtype=str(x.dtype), shape=list(x.shape), chunks=list(chunks))
    if codecs == ['sharding_indexed']:
        # シャード: chunks は内側のチャンク、shards は chunk_grid の形(zarr-python が書いた zarr.json から取る)
        sc = meta['codecs'][0]['configuration']
        case.update(chunks=list(sc['chunk_shape']), shards=list(meta['chunk_grid']['configuration']['chunk_shape']),
                    inner_codecs=[c['name'] for c in sc['codecs']], index_location=sc.get('index_location', 'end'),
                    index_codecs=[c['name'] for c in sc.get('index_codecs', [])])
    case.update(fill_value=meta['fill_value'], codecs=codecs, chunk_key_encoding=meta['chunk_key_encoding'], **desc)
    cases.append(case)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--out', default=os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 't', 'data'))
    a = ap.parse_args()
    out = os.path.normpath(a.out)
    if os.path.isdir(out):
        shutil.rmtree(out)
    os.makedirs(out)
    cases = []
    raw = dict(compressors=None, filters=None)

    # 全型: (7,5) をチャンク (3,2) で(両方の次元に端の欠けたチャンク)、圧縮なし
    for dt in ALL_DTYPES:
        make(out, 'dtype_' + dt, sample(dt, (7, 5)), (3, 2), cases, {}, **raw)

    x16 = sample('int16', (7, 5))
    make(out, 'gzip', x16, (3, 2), cases, {}, compressors=GzipCodec(level=5), filters=None)
    make(out, 'zstd', x16, (3, 2), cases, {}, compressors=ZstdCodec(level=0), filters=None)
    make(out, 'zstd_checksum', x16, (3, 2), cases, {}, compressors=ZstdCodec(level=3, checksum=True), filters=None)
    make(out, 'crc32c', x16, (3, 2), cases, {}, compressors=Crc32cCodec(), filters=None)
    make(out, 'gzip_crc32c', x16, (3, 2), cases, {}, compressors=[GzipCodec(level=1), Crc32cCodec()], filters=None)
    make(out, 'big_endian', x16, (3, 2), cases, {}, serializer=BytesCodec(endian='big'), **raw)
    make(out, 'big_endian_f64_zstd', sample('float64', (7, 5)), (3, 2), cases, {},
         serializer=BytesCodec(endian='big'), compressors=ZstdCodec(level=1), filters=None)
    make(out, 'big_endian_c128', sample('complex128', (7, 5)), (3, 2), cases, {},
         serializer=BytesCodec(endian='big'), **raw)
    make(out, 'transpose', x16, (3, 2), cases, {}, filters=[TransposeCodec(order=(1, 0))], compressors=None)
    make(out, 'transpose_big_gzip', x16, (3, 2), cases, {}, filters=[TransposeCodec(order=(1, 0))],
         serializer=BytesCodec(endian='big'), compressors=GzipCodec(level=6))
    # 3 次元・正方でない転置(order の向きの取り違えを落とす)
    x3 = sample('int32', (4, 5, 6))
    make(out, 'nd3', x3, (3, 2, 4), cases, {}, **raw)
    make(out, 'nd3_transpose', x3, (3, 2, 4), cases, {}, filters=[TransposeCodec(order=(2, 0, 1))], compressors=None)
    make(out, 'nd1', sample('float32', (11,)), (4,), cases, {}, **raw)
    # チャンクのキーの付け方
    make(out, 'key_v2', x16, (3, 2), cases, {}, chunk_key_encoding={'name': 'v2', 'separator': '.'}, **raw)
    make(out, 'key_default_dot', x16, (3, 2), cases, {}, chunk_key_encoding={'name': 'default', 'separator': '.'}, **raw)
    # fill value: 一部だけ書く(書かないチャンクはファイルが無い)
    make(out, 'fill_int16', x16, (3, 2), cases, {'region': [[(0, 3), (0, 2)], [(4, 7), (3, 5)]]},
         fill_value=-7, **raw)
    make(out, 'fill_f32_nan', sample('float32', (7, 5)), (3, 2), cases, {'region': [[(3, 6), (2, 4)]]},
         fill_value=np.nan, **raw)
    make(out, 'fill_c64', sample('complex64', (7, 5)), (3, 2), cases, {'region': [[(0, 3), (0, 2)]]},
         fill_value=complex(1.5, -2.0), **raw)
    # 脳波らしい形: (時間, ch) で、チャンクは「時間 × 全チャンネル」、dimension_names つき
    eeg = sample('int16', (1003, 4))
    make(out, 'eeg_like', eeg, (250, 4), cases, {}, dimension_names=('time', 'channel'),
         attributes={'sampling_rate_hz': 500, 'units': 'uV'}, compressors=GzipCodec(level=1), filters=None)

    # シャード(sharding_indexed)。端のシャードには配列の外に出る内側のチャンク(空)がある
    make(out, 'shard_gzip', x16, (2, 2), cases, {}, shards=(4, 4), compressors=GzipCodec(level=1), filters=None)
    # インデックスを先頭に、インデックスの crc32c なし、内側に転置とビッグエンディアン
    make(out, 'shard_start', sample('int16', (9, 6)), (9, 6), cases, {},
         serializer=ShardingCodec(chunk_shape=(3, 2), index_location='start',
                                  codecs=[TransposeCodec(order=(1, 0)), BytesCodec(endian='big')],
                                  index_codecs=[BytesCodec(endian='little')]), compressors=None, filters=None)
    # 3 次元・シャードあたりの内側のチャンクの数が次元ごとに違う(通し番号の向きの取り違えを落とす)
    make(out, 'shard_nd3', x3, (2, 1, 3), cases, {}, shards=(4, 3, 6), compressors=None, filters=None)
    # 一部だけ書く: fill だけの内側のチャンクは空、全部が空のシャードはファイルが無い
    make(out, 'shard_fill', sample('float64', (9, 10)), (2, 3), cases, {'region': [[(0, 2), (0, 3)], [(5, 9), (7, 10)]]},
         shards=(4, 6), fill_value=-7.5, compressors=None, filters=None)
    make(out, 'shard_zstd_crc', x16, (2, 2), cases, {}, shards=(4, 4),
         compressors=[ZstdCodec(level=1, checksum=True), Crc32cCodec()], filters=None)
    make(out, 'shard_eeg', eeg, (250, 4), cases, {}, shards=(500, 4), dimension_names=('time', 'channel'),
         compressors=GzipCodec(level=1), filters=None)

    with open(os.path.join(out, 'fixtures.json'), 'w') as f:
        json.dump(dict(zarr_python=zarr.__version__, cases=cases), f, indent=1)
    print(f'{len(cases)} fixtures in {out} (zarr {zarr.__version__})')


main()
