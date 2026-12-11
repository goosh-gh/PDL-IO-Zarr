#!/usr/bin/env bash
# zarr_hdf5_bench.sh — PDL::IO::Zarr と HDF5 の速さ・大きさの比較を 2 回流して、結果を 1 つのファイルに残す
# (README の "Compared with HDF5" の表を作った手順)。Zarr 4 通り(無圧縮・gzip × シャードなし・600 秒のシャード)を
# zarr_pdl_check.pl で書いて読み、Python の zarr で照合し、HDF5 3 通りを hdf5_reference_check.py(h5py)、
# PDL::IO::HDF5 での書き・読みを zarr_hdf5_compare.pl で測る。
#
# 要るもの: PDL::IO::HDF5、Python の zarr 3.x と h5py(PY で指定。Mac では venv: python3.14 -m venv ~/venv/zarr &&
#   ~/venv/zarr/bin/pip install 'zarr>=3' h5py crc32c)。任意で Cpanel::JSON::XS。
#   gzip の読みの速さは Compress::Raw::Zlib がどの zlib を使うかで変わる(README)。
#
# 使い方:
#   bash tools/zarr_hdf5_bench.sh                                   # 作業は /tmp/zarr_bench
#   PY=~/venv/zarr/bin/python WORK=/tmp/zb bash tools/zarr_hdf5_bench.sh
# データは 1 時間 × 32ch(115 MB)。Zarr 4 通り + HDF5 4 通りで 1 GB 弱のディスクを使う。終わったら WORK を消してよい。
set -euo pipefail
SRC=${SRC:-$(cd "$(dirname "$0")/.." && pwd)}
PY=${PY:-python3}
WORK=${WORK:-/tmp/zarr_bench}
T=$SRC/tools
L=$SRC/lib
mkdir -p "$WORK" && cd "$WORK"
OUT=$WORK/bench.txt
{
echo "== $(date '+%F %T')  $(uname -mrs)"
perl -I"$L" -MPDL -MPDL::IO::Zarr -MPDL::IO::HDF5 -e 'printf "perl %vd, PDL %s, PDL::IO::Zarr %s, PDL::IO::HDF5 %s, JSON %s\n", $^V, $PDL::VERSION, $PDL::IO::Zarr::VERSION, $PDL::IO::HDF5::VERSION, ref $PDL::IO::Zarr::Meta::JSON_DECODER'
"$PY" -I -c 'import zarr, h5py; print("zarr", zarr.__version__, " h5py", h5py.__version__, "(HDF5", h5py.version.hdf5_version + ")")'
[ -f eeg_test.raw ] || perl "$T/make_zarr_testdata_eeg.pl" --out eeg_test | tail -1
for run in 1 2; do
    echo "== run $run"
    for a in "none --chunk-sec 10 --zarr raw.zarr" "none --chunk-sec 10 --shard-sec 600 --zarr rawsh.zarr" \
             "gzip --chunk-sec 10 --zarr gz.zarr"  "gzip --chunk-sec 10 --shard-sec 600 --zarr gzsh.zarr"; do
        perl -I"$L" "$T/zarr_pdl_check.pl" write eeg_test --codec $a | tail -1
    done
    for z in raw rawsh gz gzsh; do
        perl -I"$L" "$T/zarr_pdl_check.pl" read eeg_test $z.zarr --repeat 21 | tail -1 | sed "s/^/$z: /"
        "$PY" -I "$T/zarr_reference_check.py" verify eeg_test $z.zarr | tail -1 | sed "s/^/$z python verify: /"
    done
    "$PY" -I "$T/hdf5_reference_check.py" eeg_test --chunk-sec 10 --level 5 --repeat 21 2>&1 | grep -E 'write|window'
    perl -I"$L" "$T/zarr_hdf5_compare.pl" eeg_test --repeat 21 \
        eeg_test.h5py_gzip.h5 eeg_test.h5py_chunked.h5 eeg_test.h5py_contig.h5 2>&1 | grep -E 'window|returned|FAILED'
done
} 2>&1 | tee "$OUT"
echo "結果: $OUT"
