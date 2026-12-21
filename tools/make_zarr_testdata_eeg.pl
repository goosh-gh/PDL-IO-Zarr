#!/usr/bin/env perl
# make_zarr_testdata_eeg.pl
#
# PDL::IO::Zarr 開発用の基準テストデータ(擬似脳波)を作る。
#   - 乱数の種を固定した相関のある波形(ランダムウォーク)を int16 で生成する
#   - <out>.raw  : 生バイナリ。PDL の (nch, n) のメモリ順そのまま
#                  (= numpy / Zarr の C 順 (n, nch))
#   - <out>.json : 形・型・エンディアン・fs・種・チェックサム
# 1 チャンネルずつ作って詰めるので、作業に使うメモリは出力(short)の大きさと 1 チャンネル分の
# double の一時配列(数倍)で済む(10 時間 × 32ch @500 Hz で出力 1.15 GB)。
# 乱数は自動スレッド化を切って作る(set_autopthread_targ(0))。こうすると列は種と機械だけで決まり、
# CPU のスレッド数に左右されない。全チャンネルを (n, nch) で一度に作った場合の 1 スレッドの列と同じになる。
# zarr_reference_check.py がこの 2 つを読み、Python の zarr で正解の Zarr を作る。
#
# 使い方:
#   perl make_zarr_testdata_eeg.pl                       # 32ch × 1 時間 @500 Hz, 種 42
#   perl make_zarr_testdata_eeg.pl --sec 36000 --out eeg_10h
#   perl make_zarr_testdata_eeg.pl --nch 4 --sec 7 --out eeg_tiny   # 端の欠けたチャンク用

use strict;
use warnings;
use PDL;
use Getopt::Long;
use JSON::PP;
use Config;

my %o = (nch => 32, fs => 500, sec => 3600, seed => 42, step => 3, out => 'eeg_test');
GetOptions(\%o, 'nch=i', 'fs=i', 'sec=i', 'seed=i', 'step=f', 'out=s')
    or die "usage: $0 [--nch N] [--fs Hz] [--sec S] [--seed K] [--step SD] [--out PREFIX]\n";

my $n = $o{fs} * $o{sec};
# 新しい PDL は srandom、古い PDL(2.08x)は srand。
# 版が違うと同じ種でも乱数列が一致する保証はないので、checksum を .json に残す。
if (defined &PDL::srandom) { PDL::srandom($o{seed}) } else { PDL::srand($o{seed}) }

set_autopthread_targ(0);

# チャンネルごとに、時間方向に累積和 → 端を int16 範囲で抑える → (nch, n) の c 行に詰める
my $x = zeroes(short, $o{nch}, $n);
my ($sum_all, $sum_ch0) = (0, 0);
for my $c (0 .. $o{nch} - 1) {
    my $ch = short( cumusumover(grandom($n) * $o{step})->clip(-32767, 32767) );
    $x->slice("($c),:") .= $ch;
    my $s = sum($ch->double)->sclr;      # short の sum は long で溢れるので double で
    $sum_all += $s;
    $sum_ch0  = $s if $c == 0;
}

open my $fh, '>:raw', "$o{out}.raw" or die "$o{out}.raw: $!";
print {$fh} ${ $x->get_dataref };
close $fh or die "$o{out}.raw: $!";

my $endian = ($Config{byteorder} =~ /^1234/) ? 'little' : 'big';
my %meta = (
    generator   => 'make_zarr_testdata_eeg.pl',
    dtype       => 'int16',
    endian      => $endian,
    pdl_dims    => [ $o{nch}, $n ],
    c_shape     => [ $n, $o{nch} ],
    dim_names_c => [ 'time', 'channel' ],
    fs          => $o{fs},
    seconds     => $o{sec},
    seed        => $o{seed},
    step_sd     => $o{step},
    pdl_version => $PDL::VERSION,
    # 再現性の確認用(環境が違っても同じ種なら一致するかを見る)
    checksum    => {
        sum_all       => $sum_all,
        sum_ch0       => $sum_ch0,
        first8_ch0    => [ $x->slice('(0),0:7')->list ],
    },
);
open my $jf, '>', "$o{out}.json" or die "$o{out}.json: $!";
print {$jf} JSON::PP->new->canonical->pretty->encode(\%meta);
close $jf;

printf "%s.raw  dims (%d, %d)  %.1f MB  (%s-endian)\n",
    $o{out}, $o{nch}, $n, (-s "$o{out}.raw") / 1e6, $endian;
printf "range [%d, %d]  sum_all %s\n", $x->min, $x->max, $meta{checksum}{sum_all};
if (open my $st, '<', '/proc/self/status') {      # Linux のみ(macOS は /usr/bin/time -l で)
    while (<$st>) { printf "peak memory %8.0f MB (VmHWM)\n", $1 / 1024 if /^VmHWM:\s+(\d+)\s+kB/ }
}
