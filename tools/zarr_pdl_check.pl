#!/usr/bin/env perl
# zarr_pdl_check.pl
#
# PDL::IO::Zarr を実際の大きさの擬似脳波で確かめる(zarr_reference_check.py の PDL 側の相方)。
# make_zarr_testdata_eeg.pl の <prefix>.raw / <prefix>.json を正解とする。
#
#   read  <prefix> <zarr>  : Zarr(例: zarr_reference_check.py make が作った基準)を PDL::IO::Zarr で読み、
#                            raw と全要素・30 秒窓で照合し、読み出しの時間を表示する(終了コード 0/1)
#   write <prefix>         : raw を PDL::IO::Zarr で Zarr に書き、時間・大きさ・ファイル数を表示する。
#                            できたものは zarr_reference_check.py verify <prefix> <zarr> で Python 側から照合する
#
# 使い方:
#   perl tools/zarr_pdl_check.pl read  eeg_test eeg_test.zarr
#   perl tools/zarr_pdl_check.pl write eeg_test --codec zstd --chunk-sec 10 --zarr eeg_test.pdl.zarr
#   perl tools/zarr_pdl_check.pl write eeg_test --codec gzip --chunk-sec 10 --shard-sec 600 --zarr eeg_test.shard.pdl.zarr
#   python3 tools/zarr_reference_check.py verify eeg_test eeg_test.pdl.zarr

use strict;
use warnings;
use PDL::LiteF;
use PDL::IO::Zarr qw(rzarr wzarr);
use JSON::PP;
use Getopt::Long;
use File::Find;
use Time::HiRes qw(time);

my $cmd = shift // '';
my %o = ('chunk-sec' => 10, codec => 'zstd');
GetOptions(\%o, 'chunk-sec=f', 'shard-sec=f', 'codec=s', 'level=i', 'zarr=s', 'repeat=i')
    or die "usage: $0 read PREFIX ZARR | write PREFIX [--codec zstd|gzip|none] [--level N] [--chunk-sec S] [--shard-sec S] [--zarr OUT]\n";
my $prefix = shift // die "no prefix\n";

my $meta = decode_json(do { local (@ARGV, $/) = "$prefix.json"; <> });
my %T = (int16 => 'short', int32 => 'long', float32 => 'float', float64 => 'double');
my $native = pack('s', 1) eq "\x01\x00" ? 'little' : 'big';
die "$prefix.raw is $meta->{endian}-endian, this machine is $native-endian\n" unless $meta->{endian} eq $native;
my $x = zeroes(PDL::Type->new($T{ $meta->{dtype} } // die "dtype $meta->{dtype}\n"), @{ $meta->{pdl_dims} });
{
    open my $fh, '<:raw', "$prefix.raw" or die "$prefix.raw: $!";
    my $n = sysread($fh, ${ $x->get_dataref }, -s "$prefix.raw");
    $x->upd_data;
}
my ($nch, $n) = $x->dims;
my $fs = $meta->{fs};
my $w = int(30 * $fs);
my $s0 = int($n / 2) - int($w / 2);
$s0 = 0 if $s0 < 0;
my $win = ':,' . $s0 . ':' . ($s0 + $w - 1 < $n - 1 ? $s0 + $w - 1 : $n - 1);

sub tree {
    my ($p) = @_;
    my ($nf, $nb) = (0, 0);
    find(sub { return unless -f; $nf++; $nb += -s _ }, $p);
    return ($nf, $nb);
}

if ($cmd eq 'read') {
    my $zp = shift // die "no zarr path\n";
    my $z = PDL::IO::Zarr->open($zp);
    printf "%s: dims (%s), chunks (%s), shards (%s), codecs %s\n", $zp, join(',', $z->dims), join(',', $z->chunk_dims),
        join(',', $z->shard_dims), join('+', map { $_->{name} } @{ $z->codecs });
    my $t = time;
    my $all = $z->read;
    my $tf = time - $t;
    my $ok_all = (($all->dims == $x->dims) && ($all == $x)->min->sclr) ? 1 : 0;
    my @tw;
    for (1 .. ($o{repeat} // 5)) {
        $t = time;    # 開くところから(hdf5_reference_check.py・zarr_hdf5_compare.pl と同じ条件)
        my $g = PDL::IO::Zarr->open($zp)->read($win);
        push @tw, time - $t;
        $ok_all &&= (($g == $x->slice($win))->min->sclr ? 1 : 0);
    }
    @tw = sort { $a <=> $b } @tw;
    printf "full read %.2f s (%.1f MB)  30 s window [%s] open+read %.2f ms (median of %d)  equal=%s\n",
        $tf, $x->nelem * PDL::Core::howbig($x->get_datatype) / 1e6, $win, 1e3 * $tw[@tw / 2], scalar @tw,
        $ok_all ? 'True' : 'False';
    exit($ok_all ? 0 : 1);
} elsif ($cmd eq 'write') {
    my $zp = $o{zarr} // "$prefix.pdl.zarr";
    my $chunk = int($o{'chunk-sec'} * $fs);
    my @shard = $o{'shard-sec'} ? (shards => [$nch, int($o{'shard-sec'} * $fs)]) : ();
    my $t = time;
    wzarr($x, $zp, chunks => [$nch, $chunk], @shard, compressor => $o{codec}, (defined $o{level} ? (level => $o{level}) : ()),
          dimension_names => [reverse @{ $meta->{dim_names_c} }], overwrite => 1,
          attributes => { sampling_rate_hz => $fs, source => $meta->{generator}, seed => $meta->{seed} });
    my $tw = time - $t;
    my ($nf, $nb) = tree($zp);
    printf "%s: write %.2f s  %.1f MB (raw %.1f MB)  files %d  chunks (%d, %d)%s codec %s\n",
        $zp, $tw, $nb / 1e6, (-s "$prefix.raw") / 1e6, $nf, $nch, $chunk,
        (@shard ? " shards ($nch, " . $shard[1][1] . ")" : ""), $o{codec};
} else {
    die "usage: $0 read PREFIX ZARR | write PREFIX [options]\n";
}
