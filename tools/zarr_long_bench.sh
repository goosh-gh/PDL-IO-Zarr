#!/bin/sh
# zarr_long_bench.sh
#
# 長い記録(既定 32ch × 10 時間 @500 Hz)で PDL::IO::Zarr の書き込み・全体の読み込み・30 秒窓の読み込みを
# 測る一式(zarr_long_bench.pl を段階ごとに別のプロセスで流す)。結果は zarr_long_bench_<秒>s.txt に残す。
# データが無ければ make_zarr_testdata_eeg.pl で作る(10 時間で raw 1.15 GB。Zarr も最大で同じくらい)。
# macOS では各段階のピークのメモリを /usr/bin/time -l で測る(Linux はスクリプトが /proc から表示する)。
#
#   sh tools/zarr_long_bench.sh                 # 10 時間(36000 秒)
#   SEC=3600 sh tools/zarr_long_bench.sh        # 1 時間で手早く
#   KEEP=1 sh tools/zarr_long_bench.sh          # 書いた .zarr を消さずに残す
#   CONFIGS="gzip:600 zstd:600" sh tools/zarr_long_bench.sh   # 構成を選ぶ(圧縮:シャードの秒、0 はシャードなし)
#
# 作業ディレクトリ(既定は ./long_bench)に raw と .zarr を置く。WORK=... で変えられる。

set -e
T=$(cd "$(dirname "$0")" && pwd)
SEC=${SEC:-36000}
WORK=${WORK:-long_bench}
P=eeg_${SEC}s
mkdir -p "$WORK"
cd "$WORK"
OUT="zarr_long_bench_${SEC}s.txt"

run() {
    if [ "$(uname)" = Darwin ]; then
        /usr/bin/time -l perl "$T/zarr_long_bench.pl" "$@" 2> time.err || { cat time.err; return 1; }
        awk '/maximum resident set size/ { printf "peak memory %8.0f MB (time -l)\n", $1 / 1048576 }' time.err
    else
        perl "$T/zarr_long_bench.pl" "$@"
    fi
}

{
    echo "== $(date '+%Y-%m-%d %H:%M')  $(uname -sm)  SEC=$SEC"
    if [ ! -f "$P.raw" ]; then
        echo "-- generate"
        if [ "$(uname)" = Darwin ]; then
            /usr/bin/time -l perl "$T/make_zarr_testdata_eeg.pl" --sec "$SEC" --out "$P" 2> time.err
            awk '/maximum resident set size/ { printf "peak memory %8.0f MB (time -l)\n", $1 / 1048576 }' time.err
        else
            perl "$T/make_zarr_testdata_eeg.pl" --sec "$SEC" --out "$P"
        fi
    fi
    echo "-- load"
    run load "$P" | grep -v '^PDL '

    if [ -z "$CONFIGS" ]; then
        CONFIGS="gzip:0 gzip:600 none:0"
        if perl -MCompress::Stream::Zstd -e 1 2>/dev/null; then CONFIGS="$CONFIGS zstd:0 zstd:600"; fi
    fi
    for c in $CONFIGS; do
        comp=${c%:*}; shard=${c#*:}
        if [ "$shard" = 0 ]; then z="$P.$comp.zarr"; echo "-- $comp, no shards"
        else z="$P.$comp.shard$shard.zarr"; echo "-- $comp, shards of $shard s"; fi
        run write  "$P" "$z" --compressor "$comp" --shard-sec "$shard" | grep -v '^PDL '
        run read   "$P" "$z" | grep -v '^PDL '
        run window "$P" "$z" | grep -v '^PDL '
        [ -n "$KEEP" ] || rm -rf "$z"
    done
    perl -MPDL::IO::Zarr -e 'printf "PDL %s, PDL::IO::Zarr %s\n", $PDL::VERSION, $PDL::IO::Zarr::VERSION'
} 2>&1 | tee -a "$OUT"
rm -f time.err
echo "(results appended to $WORK/$OUT)"
