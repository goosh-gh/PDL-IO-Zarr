#!/usr/bin/env perl
# zarr_hdf5_compare.pl
#
# PDL::IO::Zarr と HDF5 を比べるための、PDL::IO::HDF5 側。make_zarr_testdata_eeg.pl の
# <prefix>.raw / <prefix>.json を正解とする(hdf5_reference_check.py の相方)。
#
#   1. PDL::IO::HDF5 で書く: set($x) だけ(連続領域)と set($x, unlimited => 1)。
#      書けたかどうか、時間、大きさ、h5dump -p で見たレイアウト(チャンクの形・フィルタ)を表示する
#   2. PDL::IO::HDF5 で読む: 1 で書いたものと、引数で渡した .h5(hdf5_reference_check.py が書いたものなど)の
#      /eeg を、全体と 30 秒窓(get($start, $end) の hyperslab。zarr_pdl_check.pl と同じ位置、
#      --repeat 回の中央値)で読み、raw と全要素で照合する。時間はどちらもファイルを開くところから
#      (開いたまま同じ窓を読み直すと、HDF5 のチャンクのキャッシュから返るため)
#
# 使い方:
#   perl tools/zarr_hdf5_compare.pl eeg_test                                   # 1 と、1 で書いたものの 2
#   perl tools/zarr_hdf5_compare.pl eeg_test eeg_test.h5py_gzip.h5 eeg_test.h5py_chunked.h5 eeg_test.h5py_contig.h5
#   perl tools/zarr_hdf5_compare.pl eeg_test --no-write eeg_test.h5py_gzip.h5  # 2 だけ

use strict;
use warnings;
use PDL::LiteF;
use PDL::IO::HDF5;
use JSON::PP;
use Getopt::Long;
use Time::HiRes qw(time);

my %o = (repeat => 21);
GetOptions(\%o, 'repeat=i', 'no-write')
    or die "usage: $0 PREFIX [--repeat N] [--no-write] [FILE.h5 ...]\n";
my $prefix = shift // die "usage: $0 PREFIX [--repeat N] [--no-write] [FILE.h5 ...]\n";
my @read = @ARGV;

my $meta = decode_json(do { local (@ARGV, $/) = "$prefix.json"; <> });
die "dtype $meta->{dtype}: only int16 is handled here\n" unless $meta->{dtype} eq 'int16';
my $x = zeroes(short, @{ $meta->{pdl_dims} });
{
    open my $fh, '<:raw', "$prefix.raw" or die "$prefix.raw: $!";
    sysread($fh, ${ $x->get_dataref }, -s "$prefix.raw");
    $x->upd_data;
}
my ($nch, $n) = $x->dims;
my $fs = $meta->{fs};
my $w = int(30 * $fs);
my $s0 = int($n / 2) - int($w / 2);
$s0 = 0 if $s0 < 0;
my $s1 = $s0 + $w - 1;
printf "PDL %s, PDL::IO::HDF5 %s; data (%d, %d) short %.1f MB\n", $PDL::VERSION, $PDL::IO::HDF5::VERSION,
    $nch, $n, $x->nelem * 2 / 1e6;

sub layout {
    my ($f) = @_;
    my $h5dump = `sh -c 'command -v h5dump' 2>/dev/null`;
    return '(h5dump not found)' unless $h5dump;
    my $t = `h5dump -p -H -d /eeg '$f' 2>&1`;
    my $l = $t =~ /LAYOUT \{\s*(\w+)/ ? $1 : '?';
    my $c = $t =~ /CHUNKED \( ([\d, ]+) \)/ ? " ($1)" : '';
    my $flt = $t =~ /FILTERS \{\s*(.*?)\s*\}\s*FILLVALUE/s ? $1 : '?';
    $flt =~ s/\s+/ /g;
    $flt = 'none' if $flt =~ /^NONE/;
    return "layout $l$c, filters $flt";
}

unless ($o{'no-write'}) {
    for my $case (['set', []], ['set_unlimited', [unlimited => 1]]) {
        my ($name, $opt) = @$case;
        my $f = "$prefix.pdl_hdf5_$name.h5";
        unlink $f;
        my @warn;
        local $SIG{__WARN__} = sub { push @warn, $_[0] };
        my $t = time;
        my $ok = eval {
            my $h = PDL::IO::HDF5->new(">$f");
            my $d = $h->dataset('eeg');
            my $r = $d->set($x, @$opt);
            undef $d; undef $h;
            $r;
        };
        my $tw = time - $t;
        my $err = $@ || join('', @warn);
        $err =~ s/\s+/ /g;
        printf "%s: set(\$x%s) %s  write %.2f s  %.1f MB  %s\n", $f, (@$opt ? ', ' . join(' => ', @$opt) : ''),
            ($ok ? 'returned 1' : "FAILED ($err)"), $tw, (-s $f // 0) / 1e6, (-e $f ? layout($f) : '');
        push @read, $f if $ok;
    }
}

for my $f (@read) {
    my $t = time;
    my $all = PDL::IO::HDF5->new($f)->dataset('eeg')->get;
    my $tf = time - $t;
    my $eq = (join(',', $all->dims) eq join(',', $x->dims) && ($all == $x)->all) ? 1 : 0;
    my @tw;
    my $st = pdl(indx, 0, $s0);
    my $en = pdl(indx, $nch - 1, $s1);
    for (1 .. $o{repeat}) {    # 毎回開いて読み、閉じる(開いたままだと HDF5 のチャンクのキャッシュから返る)
        $t = time;
        my $h = PDL::IO::HDF5->new($f);
        my $d = $h->dataset('eeg');
        my $g = $d->get($st, $en);
        undef $d; undef $h;
        push @tw, time - $t;
        $eq &&= (join(',', $g->dims) eq join(',', $nch, $w) && ($g == $x->slice(":,$s0:$s1"))->all) ? 1 : 0;
    }
    @tw = sort { $a <=> $b } @tw;
    printf "%s (%s): PDL::IO::HDF5 full open+read %.3f s  30 s window [:,%d:%d] open+read %.2f ms (median of %d)  equal=%s\n",
        $f, layout($f), $tf, $s0, $s1, 1e3 * $tw[@tw / 2], scalar @tw, $eq ? 'True' : 'False';
}
