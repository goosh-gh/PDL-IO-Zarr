#!/usr/bin/env perl
# make_zarr_testdata_eeg.pl
#
# PDL::IO::Zarr 開発用の基準テストデータ(擬似脳波)を作る。
#   - 乱数の種を固定した相関のある波形(ランダムウォーク)を int16 で生成する
#   - <out>.raw  : 生バイナリ。PDL の (nch, n) のメモリ順そのまま
#                  (= numpy / Zarr の C 順 (n, nch))
#   - <out>.json : 形・型・エンディアン・fs・種・チェックサム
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

# 時間方向(dim0)に累積和 → 端を int16 範囲で抑える → (nch, n) に並べ替えて実体化
my $x = short( cumusumover(grandom($n, $o{nch}) * $o{step})->clip(-32767, 32767) )
        ->xchg(0, 1)->copy;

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
        sum_all       => sum($x->double)->sclr,
        sum_ch0       => sum($x->slice('(0),:')->double)->sclr,
        first8_ch0    => [ $x->slice('(0),0:7')->list ],
    },
);
open my $jf, '>', "$o{out}.json" or die "$o{out}.json: $!";
print {$jf} JSON::PP->new->canonical->pretty->encode(\%meta);
close $jf;

printf "%s.raw  dims (%d, %d)  %.1f MB  (%s-endian)\n",
    $o{out}, $o{nch}, $n, (-s "$o{out}.raw") / 1e6, $endian;
printf "range [%d, %d]  sum_all %s\n", $x->min, $x->max, $meta{checksum}{sum_all};
